import test from 'node:test';
import assert from 'node:assert/strict';
import fs from 'node:fs';
import os from 'node:os';
import path from 'node:path';
import { createRequire } from 'node:module';

const require = createRequire(import.meta.url);
const kitManager = require('../src/core/kit-manager.js');

function buildElf64Aarch64({ dynamic = false } = {}) {
  const ePhoff = 64;
  const ePhentsize = 56;
  const ePhnum = dynamic ? 2 : 1;
  const buf = Buffer.alloc(64 + ePhnum * ePhentsize + 32);

  buf[0] = 0x7f;
  buf[1] = 0x45;
  buf[2] = 0x4c;
  buf[3] = 0x46;
  buf[4] = 2; // ELFCLASS64
  buf[5] = 1; // ELFDATA2LSB
  buf[6] = 1; // EV_CURRENT
  buf.writeUInt16LE(2, 16); // ET_EXEC
  buf.writeUInt16LE(183, 18); // EM_AARCH64
  buf.writeUInt32LE(1, 20);
  buf.writeBigUInt64LE(BigInt(ePhoff), 32);
  buf.writeUInt16LE(64, 52);
  buf.writeUInt16LE(ePhentsize, 54);
  buf.writeUInt16LE(ePhnum, 56);

  // First program header: PT_INTERP (3) if dynamic, else PT_LOAD (1)
  buf.writeUInt32LE(dynamic ? 3 : 1, ePhoff);
  if (dynamic) {
    buf.writeUInt32LE(1, ePhoff + ePhentsize); // PT_LOAD
  }
  return buf;
}

function createStubKit(rootDir, { manifest = undefined, veronaBytes = null, rescueSize = kitManager.EXPECTED_RESCUE_SIZE } = {}) {
  fs.mkdirSync(path.join(rootDir, 'payload', 'rootfs'), { recursive: true });
  fs.writeFileSync(path.join(rootDir, 'sata.uImage'), 'uimage');
  fs.writeFileSync(path.join(rootDir, 'rescue.sata.dtb'), 'dtb');
  fs.writeFileSync(path.join(rootDir, 'rescue.root.sata.cpio.gz_pad.img'), Buffer.alloc(rescueSize));
  fs.writeFileSync(path.join(rootDir, 'SHA256SUMS'), 'stub\n');
  fs.writeFileSync(path.join(rootDir, 'payload', 'sataboot-rootfs.bin'), 'initrd');
  fs.writeFileSync(path.join(rootDir, 'payload', 'modules.tar.xz'), 'modules');
  fs.writeFileSync(path.join(rootDir, 'payload', 'verona-tool'), veronaBytes || buildElf64Aarch64({ dynamic: false }));
  fs.writeFileSync(path.join(rootDir, 'payload', 'rootfs', 'debian13-arm64.tar.xz'), 'deb');
  fs.writeFileSync(path.join(rootDir, 'payload', 'rootfs', 'alpine324-arm64.tar.xz'), 'alp');
  if (manifest !== undefined) {
    const content = typeof manifest === 'string' ? manifest : JSON.stringify(manifest, null, 2);
    fs.writeFileSync(path.join(rootDir, 'manifest.json'), content, 'utf8');
  }
}

test('detectElfLinking distinguishes static aarch64 ELF, dynamic ELF, and non-ELF', () => {
  const tmp = fs.mkdtempSync(path.join(os.tmpdir(), 'wdmch-elf-test-'));
  try {
    const staticPath = path.join(tmp, 'verona-static');
    const dynPath = path.join(tmp, 'verona-dyn');
    const scriptPath = path.join(tmp, 'script.sh');
    fs.writeFileSync(staticPath, buildElf64Aarch64({ dynamic: false }));
    fs.writeFileSync(dynPath, buildElf64Aarch64({ dynamic: true }));
    fs.writeFileSync(scriptPath, '#!/bin/sh\nexit 0\n');

    assert.deepEqual(kitManager.detectElfLinking(staticPath), { isElf: true, linking: 'static', arch: 'arm64' });
    assert.deepEqual(kitManager.detectElfLinking(dynPath), { isElf: true, linking: 'dynamic', arch: 'arm64' });
    assert.deepEqual(kitManager.detectElfLinking(scriptPath), { isElf: false, linking: 'unknown', arch: null });
  } finally {
    fs.rmSync(tmp, { recursive: true, force: true });
  }
});

test('inspectKit extracts full manifest.json metadata and ZRAM algorithms', () => {
  const tmp = fs.mkdtempSync(path.join(os.tmpdir(), 'wdmch-kit-test-'));
  try {
    createStubKit(tmp, {
      manifest: {
        project: 'galerio/WDMCH',
        kernel_tag: 'v6.18.59',
        kernel_release: '6.18.59',
        kernel_commit: '9df4acc462f7826ce4b932cb8b7c7bf981dab604',
        verona_tag: 'v1.0',
        verona_linking: 'static',
        verona_static: true,
        zram_algorithms: ['lzo-rle', 'lzo', 'zstd'],
        debian_suite: 'trixie',
        alpine_release: '3.24.4',
      },
    });
    const res = kitManager.inspectKit(tmp);
    assert.equal(res.ready, true);
    assert.equal(res.hasDebian13, true);
    assert.equal(res.hasAlpine324, true);
    assert.equal(res.kitMeta.hasManifest, true);
    assert.equal(res.kitMeta.kernelRelease, '6.18.59');
    assert.equal(res.kitMeta.kernelCommitShort, '9df4acc462f7');
    assert.equal(res.kitMeta.veronaTag, 'v1.0');
    assert.equal(res.kitMeta.veronaStatic, true);
    assert.equal(res.kitMeta.veronaLinking, 'static');
    assert.equal(res.kitMeta.veronaArch, 'arm64');
    assert.equal(res.kitMeta.debianSuite, 'trixie');
    assert.equal(res.kitMeta.alpineRelease, '3.24.4');
    assert.deepEqual(res.kitMeta.zramAlgorithms, ['lzo-rle', 'lzo', 'zstd']);
  } finally {
    fs.rmSync(tmp, { recursive: true, force: true });
  }
});

test('inspectKit falls back gracefully when manifest.json is missing or corrupt', () => {
  const tmp = fs.mkdtempSync(path.join(os.tmpdir(), 'wdmch-kit-nomanifest-'));
  try {
    createStubKit(tmp, { manifest: '{corrupt-json', veronaBytes: buildElf64Aarch64({ dynamic: true }) });
    const res = kitManager.inspectKit(tmp);
    assert.equal(res.ready, true);
    assert.equal(res.kitMeta.hasManifest, false);
    assert.equal(res.kitMeta.veronaLinking, 'dynamic');
    assert.equal(res.kitMeta.veronaStatic, false);
    assert.deepEqual(res.kitMeta.zramAlgorithms, ['lzo-rle', 'lzo']);
  } finally {
    fs.rmSync(tmp, { recursive: true, force: true });
  }
});

test('inspectKit rejects invalid rescue size', () => {
  const tmp = fs.mkdtempSync(path.join(os.tmpdir(), 'wdmch-kit-badsize-'));
  try {
    createStubKit(tmp, { rescueSize: 1024 });
    const res = kitManager.inspectKit(tmp);
    assert.equal(res.ready, false);
    assert.equal(res.reason, 'bad_rescue_size');
  } finally {
    fs.rmSync(tmp, { recursive: true, force: true });
  }
});

test('verifySha256SumsFile supports multi-asset filtering, fails closed when missing, and blocks traversal', async () => {
  const crypto = require('node:crypto');
  const tmp = fs.mkdtempSync(path.join(os.tmpdir(), 'wdmch-sums-test-'));
  try {
    const zipData = Buffer.from('fake-kit-zip-content');
    const zipHash = crypto.createHash('sha256').update(zipData).digest('hex');
    fs.writeFileSync(path.join(tmp, 'wdmch-usb-kit-v1.zip'), zipData);
    const sumsPath = path.join(tmp, 'SHA256SUMS');
    fs.writeFileSync(
      sumsPath,
      [
        `${zipHash}  wdmch-usb-kit-v1.zip`,
        `${'a'.repeat(64)}  WDMCH-Installer-win-x64.exe`,
        `${'b'.repeat(64)}  WDMCH-Installer-linux-x64.AppImage`,
      ].join('\n') + '\n',
      'utf8'
    );

    // Filtered to only the downloaded zip: must succeed even though GUI installers are absent
    await kitManager.verifySha256SumsFile(tmp, sumsPath, { onlyFiles: ['wdmch-usb-kit-v1.zip'] });

    // Filtered to a file missing from SHA256SUMS: must fail closed
    await assert.rejects(
      () => kitManager.verifySha256SumsFile(tmp, sumsPath, { onlyFiles: ['not-listed.zip'] }),
      /Missing required entry/
    );

    // Path traversal entry in SHA256SUMS: must reject
    const evilSums = path.join(tmp, 'EVIL_SUMS');
    fs.writeFileSync(evilSums, `${zipHash}  ../escape.txt\n`, 'utf8');
    await assert.rejects(() => kitManager.verifySha256SumsFile(tmp, evilSums), /Path traversal/);
  } finally {
    fs.rmSync(tmp, { recursive: true, force: true });
  }
});

test('extractZipSafely extracts valid archives and rejects zip-slip entries', () => {
  const AdmZip = require('adm-zip');
  const tmp = fs.mkdtempSync(path.join(os.tmpdir(), 'wdmch-zipslip-test-'));
  try {
    const goodZipPath = path.join(tmp, 'good.zip');
    const goodZip = new AdmZip();
    goodZip.addFile('hello.txt', Buffer.from('world'));
    goodZip.writeZip(goodZipPath);
    const outGood = path.join(tmp, 'out-good');
    fs.mkdirSync(outGood);
    kitManager.extractZipSafely(goodZipPath, outGood);
    assert.equal(fs.readFileSync(path.join(outGood, 'hello.txt'), 'utf8'), 'world');

    const badZipPath = path.join(tmp, 'bad.zip');
    const badZip = new AdmZip();
    badZip.addFile('safe.txt', Buffer.from('ok'));
    badZip.getEntries()[0].entryName = '../evil.txt';
    badZip.writeZip(badZipPath);
    const outBad = path.join(tmp, 'out-bad');
    fs.mkdirSync(outBad);
    assert.throws(() => kitManager.extractZipSafely(badZipPath, outBad), /Zip-slip/);
    assert.equal(fs.existsSync(path.join(tmp, 'evil.txt')), false);
  } finally {
    fs.rmSync(tmp, { recursive: true, force: true });
  }
});
