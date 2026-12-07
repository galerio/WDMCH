import test from 'node:test';
import assert from 'node:assert/strict';
import fs from 'node:fs';
import path from 'node:path';
import { fileURLToPath } from 'node:url';
import { createRequire } from 'node:module';

const require = createRequire(import.meta.url);
const configEngine = require('../src/core/config-engine.js');

const __dirname = path.dirname(fileURLToPath(import.meta.url));
const repoRoot = path.resolve(__dirname, '..', '..');

test('parses official wdmch-install.conf.example cleanly', () => {
  const raw = fs.readFileSync(path.join(repoRoot, 'config', 'wdmch-install.conf.example'), 'utf8');
  const parsed = configEngine.parseConfigText(raw);
  assert.equal(parsed.DISTRO, 'debian13');
  assert.equal(parsed.DISK_TYPE, 'auto');
  assert.equal(parsed.ROOT_SIZE_GB, 20);
  assert.equal(parsed.DATA_SIZE_GB, 'auto');
  assert.equal(parsed.OVERPROVISION_PCT, 'auto');
  assert.equal(parsed.ZRAM_ALGO, 'lzo-rle');
  assert.equal(parsed.ENABLE_USB_AUTOMOUNT, 'no');
  assert.equal(configEngine.getDefaultConfig().ZRAM_ALGO, 'lzo-rle');
});

test('handles CRLF line endings and round-trip serialization', () => {
  const crlf = 'DISTRO="alpine324"\r\nROOT_SIZE_GB=16\r\nHOSTNAME="nas-box"\r\nNET_MODE="static"\r\nSTATIC_IP="192.168.1.50/24"\r\nSTATIC_GW="192.168.1.1"\r\nENABLE_USB_AUTOMOUNT="yes"\r\n';
  const parsed = configEngine.parseConfigText(crlf);
  assert.equal(parsed.DISTRO, 'alpine324');
  assert.equal(parsed.ROOT_SIZE_GB, 16);
  assert.equal(parsed.ENABLE_USB_AUTOMOUNT, 'yes');
  const serialized = configEngine.serializeConfig(parsed);
  assert.ok(!serialized.includes('\r'));
  const reparsed = configEngine.parseConfigText(serialized);
  assert.deepEqual(reparsed, parsed);
});

test('rejects invalid ENABLE_USB_AUTOMOUNT value', () => {
  const cfg = { ...configEngine.getDefaultConfig(), ENABLE_USB_AUTOMOUNT: 'maybe' };
  const res = configEngine.validateConfig(cfg, {
    sshKeyContent: 'ssh-ed25519 AAAAC3NzaC1lZDI1NTE5AAAAITestKey user@host',
  });
  assert.equal(res.valid, false);
  assert.ok(res.errors.some((e) => e.field === 'ENABLE_USB_AUTOMOUNT'));
});

test('rejects unknown config keys', () => {
  assert.throws(
    () => configEngine.parseConfigText('UNKNOWN_KEY="foo"\n'),
    (err) => err.code === 'unknown_key'
  );
});

test('enforces anti-lockout SSH guard and forbidden system mountpoints', () => {
  const cfg = configEngine.getDefaultConfig();
  const noKey = configEngine.validateConfig(cfg, { hasSshKey: false, sshKeyContent: '' });
  assert.equal(noKey.valid, false);
  assert.ok(noKey.errors.some((e) => e.code === 'ssh_lockout_no_key'));

  const badMp = { ...cfg, DATA_MOUNTPOINT: '/etc' };
  const badMpRes = configEngine.validateConfig(badMp, {
    sshKeyContent: 'ssh-ed25519 AAAAC3NzaC1lZDI1NTE5AAAAITestKey user@host',
  });
  assert.equal(badMpRes.valid, false);
  assert.ok(badMpRes.errors.some((e) => e.code === 'forbidden_system_mountpoint'));

  const validRes = configEngine.validateConfig(cfg, {
    sshKeyContent: 'ssh-ed25519 AAAAC3NzaC1lZDI1NTE5AAAAITestKey user@host',
  });
  assert.equal(validRes.valid, true);
  assert.equal(validRes.errors.length, 0);
});

test('validates static IPv4 CIDR and emits stability warnings when appropriate', () => {
  const cfg = {
    ...configEngine.getDefaultConfig(),
    NET_MODE: 'static',
    STATIC_IP: '999.1.1.1/24',
    STATIC_GW: 'not-an-ip',
    ENABLE_ZRAM: 'no',
    SWAP_SIZE_GB: 0,
  };
  const res = configEngine.validateConfig(cfg, {
    sshKeyContent: 'ssh-ed25519 AAAAC3NzaC1lZDI1NTE5AAAAITestKey user@host',
  });
  assert.equal(res.valid, false);
  assert.ok(res.errors.some((e) => e.code === 'invalid_static_ip'));
  assert.ok(res.errors.some((e) => e.code === 'invalid_static_gw'));
  assert.ok(res.warnings.some((w) => w.code === 'no_swap_no_zram'));
});

test('warns on zstd/lz4 ZRAM_ALGO unless kit manifest explicitly supports it and rejects unknown algo', () => {
  const sshKeyContent = 'ssh-ed25519 AAAAC3NzaC1lZDI1NTE5AAAAITestKey user@host';

  const stockZstd = configEngine.validateConfig(
    { ...configEngine.getDefaultConfig(), ZRAM_ALGO: 'zstd' },
    { sshKeyContent }
  );
  assert.equal(stockZstd.valid, true);
  assert.ok(stockZstd.warnings.some((w) => w.code === 'zram_algo_fallback_note'));

  const stockLz4 = configEngine.validateConfig(
    { ...configEngine.getDefaultConfig(), ZRAM_ALGO: 'lz4' },
    { sshKeyContent }
  );
  assert.equal(stockLz4.valid, true);
  assert.ok(stockLz4.warnings.some((w) => w.code === 'zram_algo_fallback_note'));

  const customZstd = configEngine.validateConfig(
    { ...configEngine.getDefaultConfig(), ZRAM_ALGO: 'zstd' },
    { sshKeyContent, supportedZramAlgos: ['lzo-rle', 'lzo', 'lz4', 'zstd'] }
  );
  assert.equal(customZstd.valid, true);
  assert.ok(!customZstd.warnings.some((w) => w.code === 'zram_algo_fallback_note'));

  const badAlgo = configEngine.validateConfig(
    { ...configEngine.getDefaultConfig(), ZRAM_ALGO: 'gzip' },
    { sshKeyContent }
  );
  assert.equal(badAlgo.valid, false);
  assert.ok(badAlgo.errors.some((e) => e.code === 'invalid_zram_algo'));
});

test('warns when Alpine is selected with a dynamically linked glibc verona-tool', () => {
  const sshKeyContent = 'ssh-ed25519 AAAAC3NzaC1lZDI1NTE5AAAAITestKey user@host';

  const alpineDyn = configEngine.validateConfig(
    { ...configEngine.getDefaultConfig(), DISTRO: 'alpine324' },
    { sshKeyContent, veronaStatic: false }
  );
  assert.equal(alpineDyn.valid, true);
  assert.ok(alpineDyn.warnings.some((w) => w.code === 'verona_dynamic_alpine_warn'));

  const alpineStatic = configEngine.validateConfig(
    { ...configEngine.getDefaultConfig(), DISTRO: 'alpine324' },
    { sshKeyContent, veronaStatic: true }
  );
  assert.equal(alpineStatic.valid, true);
  assert.ok(!alpineStatic.warnings.some((w) => w.code === 'verona_dynamic_alpine_warn'));

  const debianDyn = configEngine.validateConfig(
    { ...configEngine.getDefaultConfig(), DISTRO: 'debian13' },
    { sshKeyContent, veronaStatic: false }
  );
  assert.equal(debianDyn.valid, true);
  assert.ok(!debianDyn.warnings.some((w) => w.code === 'verona_dynamic_alpine_warn'));
});

test('handles UTF-8 BOM, trailing comments after quotes, and rejects leading-zero octal uints', () => {
  const raw =
    '\uFEFFDISTRO="alpine324"   # trailing comment\r\n' +
    "STATIC_DNS='1.1.1.1 9.9.9.9'  # dns comment\n" +
    'INITIAL_ROOT_PASSWORD="secret#value" # hash inside quotes kept\n' +
    'ROOT_SIZE_GB=20 # inline\n';
  const parsed = configEngine.parseConfigText(raw);
  assert.equal(parsed.DISTRO, 'alpine324');
  assert.equal(parsed.STATIC_DNS, '1.1.1.1 9.9.9.9');
  assert.equal(parsed.INITIAL_ROOT_PASSWORD, 'secret#value');
  assert.equal(parsed.ROOT_SIZE_GB, 20);

  const octalParsed = configEngine.parseConfigText('ROOT_SIZE_GB=020\n');
  assert.equal(octalParsed.ROOT_SIZE_GB, '020');
  const octalVal = configEngine.validateConfig(octalParsed, {
    sshKeyContent: 'ssh-ed25519 AAAAC3NzaC1lZDI1NTE5AAAAITestKey user@host',
  });
  assert.equal(octalVal.valid, false);
  assert.ok(octalVal.errors.some((e) => e.field === 'ROOT_SIZE_GB'));
});
