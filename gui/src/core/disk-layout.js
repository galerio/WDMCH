'use strict';

const SECTORS_PER_MIB = 2048n;
const SECTORS_PER_GIB = 2097152n;
const GPT_TAIL_SECTORS = 34n;
const USER_START_SECTOR = 499712n; // 244 MiB (exact end of p18 CONFIG)
const MIN_DISK_SECTORS = 16777216n; // 8 GiB
const DEFAULT_SSD_OP_PCT = 15;

const GUID_MSFT_BASIC = 'EBD0A0A2-B9E5-4433-87C0-68B6B72699C7';
const GUID_LINUX_FS = '0FC63DAF-8483-4772-8E79-3D69D8477DE4';
const GUID_LINUX_SWAP = '0657FD6D-A4AB-43C4-84E5-0933C84B4F4F';

const FIXED_FIRMWARE_PARTITIONS = [
  { num: 1, start: 34n, size: 2014n, type: GUID_MSFT_BASIC, name: 'FW_TABLE' },
  { num: 2, start: 2048n, size: 65536n, type: GUID_MSFT_BASIC, name: 'KERNEL_A' },
  { num: 3, start: 67584n, size: 65536n, type: GUID_MSFT_BASIC, name: 'ROOTFS_A' },
  { num: 4, start: 133120n, size: 65536n, type: GUID_MSFT_BASIC, name: 'ROOTFS_B' },
  { num: 5, start: 198656n, size: 2048n, type: GUID_MSFT_BASIC, name: 'FDT_A' },
  { num: 6, start: 200704n, size: 2048n, type: GUID_MSFT_BASIC, name: 'FDT_B' },
  { num: 7, start: 202752n, size: 8192n, type: GUID_MSFT_BASIC, name: 'AFW_A' },
  { num: 8, start: 210944n, size: 65536n, type: GUID_MSFT_BASIC, name: 'KERNEL_B' },
  { num: 9, start: 276480n, size: 65536n, type: GUID_MSFT_BASIC, name: 'ROOTFS_GOLD' },
  { num: 10, start: 342016n, size: 2048n, type: GUID_MSFT_BASIC, name: 'FDT_GOLD' },
  { num: 11, start: 344064n, size: 8192n, type: GUID_MSFT_BASIC, name: 'AFW_B' },
  { num: 12, start: 352256n, size: 2048n, type: GUID_MSFT_BASIC, name: 'BOOTCODE32' },
  { num: 13, start: 354304n, size: 2048n, type: GUID_MSFT_BASIC, name: 'BOOTCODE64' },
  { num: 14, start: 356352n, size: 2048n, type: GUID_MSFT_BASIC, name: 'BL31' },
  { num: 15, start: 358400n, size: 2048n, type: GUID_MSFT_BASIC, name: 'BL32' },
  { num: 16, start: 360448n, size: 65536n, type: GUID_MSFT_BASIC, name: 'KERNEL_GOLD' },
  { num: 17, start: 425984n, size: 8192n, type: GUID_MSFT_BASIC, name: 'AFW_GOLD' },
  { num: 18, start: 434176n, size: 65536n, type: GUID_MSFT_BASIC, name: 'CONFIG', attrs: 'GUID:63' },
];

function resolveStoragePolicy(config, detectedDiskType = 'unknown', detectedDiskSource = '') {
  const cfgDiskType = config?.DISK_TYPE || 'auto';
  const cfgOpPct = config?.OVERPROVISION_PCT ?? 'auto';
  const cfgOpGb = Number(config?.OVERPROVISION_GB || 0);
  const cfgBlkdiscard = config?.SSD_BLKDISCARD || 'auto';
  const cfgFstrim = config?.ENABLE_FSTRIM_TIMER || 'auto';

  let diskType;
  let diskTypeSource;
  if (cfgDiskType === 'ssd') {
    diskType = 'ssd';
    diskTypeSource = 'forced (DISK_TYPE=ssd)';
  } else if (cfgDiskType === 'hdd') {
    diskType = 'hdd';
    diskTypeSource = 'forced (DISK_TYPE=hdd)';
  } else if (detectedDiskType === 'ssd' || detectedDiskType === 'hdd') {
    diskType = detectedDiskType;
    diskTypeSource = detectedDiskSource ? `auto-detected: ${detectedDiskSource}` : 'auto-detected';
  } else {
    diskType = 'ssd';
    diskTypeSource = 'auto fallback: virtual/unknown -> ssd';
  }

  let opMode;
  let opEffectivePct;
  if (cfgOpGb > 0) {
    opMode = 'explicit-gb';
    opEffectivePct = 0;
  } else if (cfgOpPct === 'auto') {
    if (diskType === 'hdd') {
      opMode = 'auto-hdd';
      opEffectivePct = 0;
    } else {
      opMode = 'auto-ssd';
      opEffectivePct = DEFAULT_SSD_OP_PCT;
    }
  } else {
    opMode = 'explicit-pct';
    opEffectivePct = Number(cfgOpPct);
  }

  const blkdiscardEffective =
    cfgBlkdiscard === 'yes' || cfgBlkdiscard === 'no'
      ? cfgBlkdiscard
      : diskType === 'ssd'
        ? 'yes'
        : 'no';

  const fstrimEffective =
    cfgFstrim === 'yes' || cfgFstrim === 'no' ? cfgFstrim : diskType === 'ssd' ? 'yes' : 'no';

  const notes = [];
  if (diskType === 'ssd' && opMode === 'explicit-pct' && opEffectivePct === 0) {
    notes.push({ code: 'ssd_zero_op_note' });
  }

  return {
    diskType,
    diskTypeSource,
    opMode,
    opEffectivePct,
    opRequestedGb: cfgOpGb,
    blkdiscardEffective,
    fstrimEffective,
    notes,
  };
}

function toMiB(sectors) {
  return Number(sectors / SECTORS_PER_MIB);
}

function toGiBFloat(sectors) {
  return Number(sectors) / Number(SECTORS_PER_GIB);
}

function computeLayout({ totalBytes, totalSectors, detectedDiskType = 'unknown', detectedDiskSource = '', config }) {
  let sectors;
  if (totalSectors !== undefined && totalSectors !== null) {
    sectors = BigInt(totalSectors);
  } else if (totalBytes !== undefined && totalBytes !== null) {
    sectors = BigInt(totalBytes) / 512n;
  } else {
    return { ok: false, error: { code: 'missing_disk_size' } };
  }

  if (sectors < MIN_DISK_SECTORS) {
    return {
      ok: false,
      error: { code: 'disk_too_small', params: { sectors: sectors.toString(), minGiB: 8 } },
    };
  }

  const policy = resolveStoragePolicy(config, detectedDiskType, detectedDiskSource);
  const warnings = [];
  const notes = [...policy.notes];

  const usableLastLba = sectors - GPT_TAIL_SECTORS;
  const maxAlignedEnd = ((usableLastLba + 1n) / SECTORS_PER_MIB) * SECTORS_PER_MIB;

  let opReqSectors;
  if (policy.opRequestedGb > 0) {
    opReqSectors = BigInt(policy.opRequestedGb) * SECTORS_PER_GIB;
  } else {
    opReqSectors = (sectors * BigInt(policy.opEffectivePct)) / 100n;
  }

  if (policy.diskType === 'hdd' && opReqSectors > 0n) {
    const opReqGib = Number(opReqSectors / SECTORS_PER_GIB);
    warnings.push({
      code: 'hdd_explicit_op_warn',
      params: { gib: opReqGib, mode: policy.opMode },
    });
  }

  const rawEnd = usableLastLba + 1n - opReqSectors;
  if (rawEnd <= USER_START_SECTOR) {
    return {
      ok: false,
      policy,
      error: {
        code: 'op_leaves_no_space',
        params: { opMiB: toMiB(opReqSectors) },
      },
    };
  }

  let usableEnd = (rawEnd / SECTORS_PER_MIB) * SECTORS_PER_MIB;
  if (usableEnd > maxAlignedEnd) {
    usableEnd = maxAlignedEnd;
  }

  const rootSizeGb = Number(config?.ROOT_SIZE_GB ?? 20);
  const swapSizeGb = Number(config?.SWAP_SIZE_GB ?? 0);
  const dataFs = config?.DATA_FS ?? 'ext4';
  const dataSizeGb = config?.DATA_SIZE_GB ?? 'auto';
  const dataMountpoint = config?.DATA_MOUNTPOINT || '/mnt/data';

  const maxTotalUserSectors = usableEnd - USER_START_SECTOR;
  const maxTotalUserGiB = Math.floor(Number(maxTotalUserSectors / SECTORS_PER_GIB));

  let cursor = USER_START_SECTOR;
  let nextPart = 19;

  // Root partition
  if (!Number.isInteger(rootSizeGb) || rootSizeGb < 4) {
    return { ok: false, policy, error: { code: 'root_too_small' } };
  }
  const rootSectors = BigInt(rootSizeGb) * SECTORS_PER_GIB;
  if (cursor + rootSectors > usableEnd) {
    return {
      ok: false,
      policy,
      error: {
        code: 'root_exceeds_space',
        params: { rootGiB: rootSizeGb, availMiB: toMiB(usableEnd - cursor) },
      },
    };
  }
  const rootPart = {
    num: nextPart,
    start: cursor,
    size: rootSectors,
    type: GUID_LINUX_FS,
    name: 'WDMCH_ROOT',
    fs: 'ext4',
    mountpoint: '/',
  };
  cursor += rootSectors;
  nextPart += 1;

  // Swap partition
  let swapPart = null;
  if (swapSizeGb > 0) {
    const swapSectors = BigInt(swapSizeGb) * SECTORS_PER_GIB;
    if (cursor + swapSectors > usableEnd) {
      return {
        ok: false,
        policy,
        error: {
          code: 'swap_exceeds_space',
          params: { rootGiB: rootSizeGb, swapGiB: swapSizeGb, availMiB: toMiB(usableEnd - rootSectors - USER_START_SECTOR) },
        },
      };
    }
    swapPart = {
      num: nextPart,
      start: cursor,
      size: swapSectors,
      type: GUID_LINUX_SWAP,
      name: 'WDMCH_SWAP',
      fs: 'swap',
      mountpoint: 'swap',
    };
    cursor += swapSectors;
    nextPart += 1;
  }

  // Data partition
  let dataPart = null;
  if (dataFs !== 'none') {
    const availForData = usableEnd - cursor;
    let dataSectors;
    if (dataSizeGb === 'auto') {
      if (availForData < SECTORS_PER_GIB) {
        return {
          ok: false,
          policy,
          error: {
            code: 'data_auto_too_small',
            params: { availMiB: toMiB(availForData) },
          },
        };
      }
      dataSectors = (availForData / SECTORS_PER_MIB) * SECTORS_PER_MIB;
    } else {
      const parsedDataGb = Number(dataSizeGb);
      if (!Number.isInteger(parsedDataGb) || parsedDataGb < 1) {
        return { ok: false, policy, error: { code: 'invalid_data_gb' } };
      }
      dataSectors = BigInt(parsedDataGb) * SECTORS_PER_GIB;
      if (dataSectors > availForData) {
        return {
          ok: false,
          policy,
          error: {
            code: 'data_exceeds_space',
            params: { dataGiB: parsedDataGb, availMiB: toMiB(availForData) },
          },
        };
      }
    }
    dataPart = {
      num: nextPart,
      start: cursor,
      size: dataSectors,
      type: GUID_LINUX_FS,
      name: 'WDMCH_DATA',
      fs: dataFs,
      mountpoint: dataMountpoint,
    };
    cursor += dataSectors;
    nextPart += 1;
  }

  const opActualSectors = usableLastLba + 1n - cursor;
  const opActualPctX10 = Number((opActualSectors * 1000n) / sectors);
  const opActualPct = opActualPctX10 / 10;

  // Compute safe UI bounds (preventing users from creating broken/unbootable layouts)
  const reserveDataFloorGiB = dataFs !== 'none' && dataSizeGb === 'auto' ? 1 : 0;
  const maxRootGiB = Math.max(4, maxTotalUserGiB - swapSizeGb - reserveDataFloorGiB);
  const maxSwapGiB = Math.min(32, Math.max(0, maxTotalUserGiB - rootSizeGb - reserveDataFloorGiB));
  const maxDataGiB = Math.max(1, Math.floor(Number((usableEnd - USER_START_SECTOR - rootSectors - (swapPart ? swapPart.size : 0n)) / SECTORS_PER_GIB)));

  const totalNum = Number(sectors);
  const pctOf = (sec) => Math.max(0, (Number(sec) / totalNum) * 100);

  const segments = [
    {
      id: 'firmware',
      label: 'p1..p18',
      sectors: USER_START_SECTOR,
      mib: toMiB(USER_START_SECTOR),
      gib: toGiBFloat(USER_START_SECTOR),
      pct: pctOf(USER_START_SECTOR),
    },
    {
      id: 'root',
      label: 'WDMCH_ROOT',
      sectors: rootPart.size,
      mib: toMiB(rootPart.size),
      gib: toGiBFloat(rootPart.size),
      pct: pctOf(rootPart.size),
    },
  ];

  if (swapPart) {
    segments.push({
      id: 'swap',
      label: 'WDMCH_SWAP',
      sectors: swapPart.size,
      mib: toMiB(swapPart.size),
      gib: toGiBFloat(swapPart.size),
      pct: pctOf(swapPart.size),
    });
  }
  if (dataPart) {
    segments.push({
      id: 'data',
      label: 'WDMCH_DATA',
      sectors: dataPart.size,
      mib: toMiB(dataPart.size),
      gib: toGiBFloat(dataPart.size),
      pct: pctOf(dataPart.size),
    });
  }
  if (opActualSectors > 0n) {
    segments.push({
      id: 'op',
      label: policy.diskType === 'ssd' ? 'OP' : 'Unallocated',
      sectors: opActualSectors,
      mib: toMiB(opActualSectors),
      gib: toGiBFloat(opActualSectors),
      pct: pctOf(opActualSectors),
    });
  }

  return {
    ok: true,
    policy,
    warnings,
    notes,
    totalSectors: sectors,
    usableEnd,
    allocatedEnd: cursor,
    totalGiB: toGiBFloat(sectors),
    totalMiB: toMiB(sectors),
    opRequestedSectors: opReqSectors,
    opActualSectors,
    opActualMiB: toMiB(opActualSectors),
    opActualGiB: toGiBFloat(opActualSectors),
    opActualPct,
    rootPart,
    swapPart,
    dataPart,
    partitions: [
      ...FIXED_FIRMWARE_PARTITIONS,
      rootPart,
      ...(swapPart ? [swapPart] : []),
      ...(dataPart ? [dataPart] : []),
    ],
    segments,
    bounds: {
      minRootGiB: 4,
      maxRootGiB,
      minSwapGiB: 0,
      maxSwapGiB,
      minDataGiB: 1,
      maxDataGiB,
      maxOpPct: 80,
    },
  };
}

function emitSfdisk(layout) {
  if (!layout || !layout.ok) {
    throw new Error('Cannot emit sfdisk script for invalid layout');
  }
  const lines = [
    'label: gpt',
    'unit: sectors',
    'first-lba: 34',
    '',
  ];
  for (const p of layout.partitions) {
    const attrs = p.attrs ? `, attrs="${p.attrs}"` : '';
    lines.push(`${p.num} : start=${p.start}, size=${p.size}, type=${p.type}, name="${p.name}"${attrs}`);
  }
  return `${lines.join('\n')}\n`;
}

module.exports = {
  SECTORS_PER_MIB,
  SECTORS_PER_GIB,
  GPT_TAIL_SECTORS,
  USER_START_SECTOR,
  MIN_DISK_SECTORS,
  DEFAULT_SSD_OP_PCT,
  FIXED_FIRMWARE_PARTITIONS,
  resolveStoragePolicy,
  computeLayout,
  emitSfdisk,
};
