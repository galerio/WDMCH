import test from 'node:test';
import assert from 'node:assert/strict';
import { createRequire } from 'node:module';

const require = createRequire(import.meta.url);
const configEngine = require('../src/core/config-engine.js');
const diskLayout = require('../src/core/disk-layout.js');

const GIB_SECTORS = 2097152n;

test('64 GiB SSD auto-resolves 15% Over-Provisioning and 1 MiB alignment', () => {
  const cfg = configEngine.getDefaultConfig();
  const layout = diskLayout.computeLayout({
    totalSectors: 64n * GIB_SECTORS,
    detectedDiskType: 'ssd',
    detectedDiskSource: 'rotational=0',
    config: cfg,
  });
  assert.equal(layout.ok, true);
  assert.equal(layout.policy.diskType, 'ssd');
  assert.equal(layout.policy.opEffectivePct, 15);
  assert.equal(layout.policy.blkdiscardEffective, 'yes');
  assert.equal(layout.rootPart.start, 499712n);
  assert.ok(layout.opActualPct >= 15.0);
  const sfdisk = diskLayout.emitSfdisk(layout);
  assert.ok(sfdisk.includes('name="CONFIG", attrs="GUID:63"'));
  assert.ok(sfdisk.includes('name="WDMCH_ROOT"'));
  assert.ok(sfdisk.includes('name="WDMCH_DATA"'));
});

test('4 TiB and 16 TiB mechanical HDDs allocate 0% OP (full NAS capacity) without BigInt overflow', () => {
  const cfg = configEngine.getDefaultConfig();
  const layout4T = diskLayout.computeLayout({
    totalSectors: 4096n * GIB_SECTORS,
    detectedDiskType: 'hdd',
    detectedDiskSource: 'rotational=1',
    config: cfg,
  });
  assert.equal(layout4T.ok, true);
  assert.equal(layout4T.policy.diskType, 'hdd');
  assert.equal(layout4T.policy.opEffectivePct, 0);
  assert.equal(layout4T.policy.blkdiscardEffective, 'no');
  assert.equal(layout4T.policy.fstrimEffective, 'no');
  assert.ok(layout4T.opActualMiB <= 1);

  const layout16T = diskLayout.computeLayout({
    totalSectors: 16384n * GIB_SECTORS,
    detectedDiskType: 'hdd',
    detectedDiskSource: 'rotational=1',
    config: cfg,
  });
  assert.equal(layout16T.ok, true);
  assert.ok(layout16T.dataPart.size > 16000n * GIB_SECTORS);
});

test('explicit OVERPROVISION_PCT > 0 on HDD emits non-blocking warning', () => {
  const cfg = { ...configEngine.getDefaultConfig(), DISK_TYPE: 'hdd', OVERPROVISION_PCT: 15 };
  const layout = diskLayout.computeLayout({
    totalSectors: 4096n * GIB_SECTORS,
    detectedDiskType: 'hdd',
    config: cfg,
  });
  assert.equal(layout.ok, true);
  assert.ok(layout.warnings.some((w) => w.code === 'hdd_explicit_op_warn'));
});

test('rejects disks smaller than 8 GiB and excessive Over-Provisioning', () => {
  const cfg = configEngine.getDefaultConfig();
  const tiny = diskLayout.computeLayout({
    totalSectors: 4n * GIB_SECTORS,
    detectedDiskType: 'ssd',
    config: cfg,
  });
  assert.equal(tiny.ok, false);
  assert.equal(tiny.error.code, 'disk_too_small');

  const tooMuchOp = diskLayout.computeLayout({
    totalSectors: 32n * GIB_SECTORS,
    detectedDiskType: 'ssd',
    config: { ...cfg, OVERPROVISION_PCT: 80, ROOT_SIZE_GB: 20 },
  });
  assert.equal(tooMuchOp.ok, false);
  assert.equal(tooMuchOp.error.code, 'root_exceeds_space');
});
