'use strict';

const ALLOWED_KEYS = new Set([
  'DISTRO',
  'DISK_TYPE',
  'ROOT_SIZE_GB',
  'SWAP_SIZE_GB',
  'DATA_SIZE_GB',
  'DATA_FS',
  'DATA_MOUNTPOINT',
  'OVERPROVISION_PCT',
  'OVERPROVISION_GB',
  'SSD_BLKDISCARD',
  'HOSTNAME',
  'TIMEZONE',
  'NET_MODE',
  'STATIC_IP',
  'STATIC_GW',
  'STATIC_DNS',
  'SSH_KEYS_FILE',
  'SSH_ALLOW_PASSWORD',
  'INITIAL_ROOT_PASSWORD',
  'ENABLE_FIREWALL',
  'ENABLE_ZRAM',
  'ZRAM_SIZE_MB',
  'ZRAM_ALGO',
  'CPU_GOVERNOR',
  'JOURNALD_VOLATILE',
  'ENABLE_FSTRIM_TIMER',
  'HDD_SPINDOWN_MINUTES',
  'ENABLE_WATCHDOG',
  'CONTAINER_RUNTIME',
  'FILESHARING',
  'INSTALL_KOPIA',
  'INSTALL_SMARTMONTOOLS',
  'INSTALL_WIREGUARD',
  'INSTALL_NUT_CLIENT',
  'UNATTENDED_UPGRADES',
  'ENABLE_USB_AUTOMOUNT',
]);

const FORBIDDEN_DATA_MOUNTPOINTS = new Set([
  '/',
  '/bin',
  '/boot',
  '/dev',
  '/etc',
  '/lib',
  '/lib64',
  '/opt',
  '/proc',
  '/root',
  '/run',
  '/sbin',
  '/sys',
  '/tmp',
  '/usr',
  '/var',
]);

const SSH_KEY_PREFIX_RE = /^(ssh-ed25519|ssh-rsa|ecdsa-sha2-nistp(?:256|384|521)|sk-ssh-ed25519@openssh\.com|sk-ecdsa-sha2-nistp256@openssh\.com)\s+[A-Za-z0-9+/=]+(?:\s+.*)?$/;

function getDefaultConfig() {
  return {
    DISTRO: 'debian13',
    DISK_TYPE: 'auto',
    ROOT_SIZE_GB: 20,
    SWAP_SIZE_GB: 0,
    DATA_SIZE_GB: 'auto',
    DATA_FS: 'ext4',
    DATA_MOUNTPOINT: '/mnt/data',
    OVERPROVISION_PCT: 'auto',
    OVERPROVISION_GB: 0,
    SSD_BLKDISCARD: 'auto',

    HOSTNAME: 'wdmch',
    TIMEZONE: 'UTC',
    NET_MODE: 'dhcp',
    STATIC_IP: '',
    STATIC_GW: '',
    STATIC_DNS: '1.1.1.1 9.9.9.9',

    SSH_KEYS_FILE: 'authorized_keys',
    SSH_ALLOW_PASSWORD: 'no',
    INITIAL_ROOT_PASSWORD: '',
    ENABLE_FIREWALL: 'yes',

    ENABLE_ZRAM: 'yes',
    ZRAM_SIZE_MB: 512,
    ZRAM_ALGO: 'lzo-rle',
    CPU_GOVERNOR: 'schedutil',
    JOURNALD_VOLATILE: 'yes',
    ENABLE_FSTRIM_TIMER: 'auto',
    HDD_SPINDOWN_MINUTES: 0,
    ENABLE_WATCHDOG: 'yes',

    CONTAINER_RUNTIME: 'docker',
    FILESHARING: 'none',
    INSTALL_KOPIA: 'no',
    INSTALL_SMARTMONTOOLS: 'yes',
    INSTALL_WIREGUARD: 'no',
    INSTALL_NUT_CLIENT: 'no',
    UNATTENDED_UPGRADES: 'yes',
    ENABLE_USB_AUTOMOUNT: 'no',
  };
}

function isStrictUintString(val) {
  return typeof val === 'string' ? /^(0|[1-9]\d*)$/.test(val) : Number.isInteger(val) && val >= 0;
}

function toUint(val) {
  if (typeof val === 'number') {
    return Number.isInteger(val) && val >= 0 ? val : null;
  }
  if (typeof val === 'string' && /^(0|[1-9]\d*)$/.test(val.trim())) {
    const n = Number(val.trim());
    return Number.isSafeInteger(n) ? n : null;
  }
  return null;
}

function stripQuotes(raw) {
  const trimmed = raw.replace(/^[ \t]+/, '');
  if (trimmed.startsWith('"')) {
    const m = trimmed.match(/^"([^"]*)"(?:[ \t]*(?:#.*)?)?$/);
    if (m) return m[1];
  }
  if (trimmed.startsWith("'")) {
    const m = trimmed.match(/^'([^']*)'(?:[ \t]*(?:#.*)?)?$/);
    if (m) return m[1];
  }
  const hashIdx = trimmed.indexOf('#');
  const noComment = hashIdx >= 0 ? trimmed.slice(0, hashIdx) : trimmed;
  return noComment.replace(/[ \t]+$/, '');
}

function parseConfigText(text) {
  if (typeof text !== 'string') {
    throw new Error('Config input must be a string');
  }
  const cfg = getDefaultConfig();
  const lines = text.replace(/^\uFEFF/, '').split(/\r?\n/);

  for (let i = 0; i < lines.length; i += 1) {
    const lineNo = i + 1;
    const trimmed = lines[i].replace(/^[ \t]+/, '');
    if (trimmed === '' || trimmed.startsWith('#')) {
      continue;
    }
    const eqIdx = trimmed.indexOf('=');
    if (eqIdx < 0) {
      const err = new Error(`Invalid syntax at line ${lineNo}: ${trimmed}`);
      err.code = 'syntax_error';
      err.line = lineNo;
      throw err;
    }
    const key = trimmed.slice(0, eqIdx).replace(/[ \t]+$/, '');
    const rawVal = trimmed.slice(eqIdx + 1);
    if (!ALLOWED_KEYS.has(key)) {
      const err = new Error(`Unknown configuration key "${key}" at line ${lineNo}`);
      err.code = 'unknown_key';
      err.key = key;
      err.line = lineNo;
      throw err;
    }
    const val = stripQuotes(rawVal);

    if (
      key === 'ROOT_SIZE_GB' ||
      key === 'SWAP_SIZE_GB' ||
      key === 'OVERPROVISION_GB' ||
      key === 'ZRAM_SIZE_MB' ||
      key === 'HDD_SPINDOWN_MINUTES'
    ) {
      cfg[key] = /^(0|[1-9]\d*)$/.test(val) ? Number(val) : val;
    } else if (key === 'DATA_SIZE_GB' || key === 'OVERPROVISION_PCT') {
      cfg[key] = val === 'auto' ? 'auto' : /^(0|[1-9]\d*)$/.test(val) ? Number(val) : val;
    } else {
      cfg[key] = val;
    }
  }

  return cfg;
}

function quoteValue(val) {
  const s = String(val ?? '');
  if (s.includes('"') || s.includes('\n') || s.includes('\r')) {
    throw new Error('Configuration value contains forbidden characters (double-quote or newline)');
  }
  return `"${s}"`;
}

function serializeConfig(rawCfg) {
  const cfg = { ...getDefaultConfig(), ...(rawCfg || {}) };
  const dataSizeLine =
    cfg.DATA_SIZE_GB === 'auto' ? 'DATA_SIZE_GB="auto"' : `DATA_SIZE_GB=${Number(cfg.DATA_SIZE_GB)}`;
  const opPctLine =
    cfg.OVERPROVISION_PCT === 'auto'
      ? 'OVERPROVISION_PCT="auto"'
      : `OVERPROVISION_PCT=${Number(cfg.OVERPROVISION_PCT)}`;

  const lines = [
    '# =============================================================================',
    '# WDMCH Declarative Installation Configuration (generated by WDMCH Installer)',
    '# =============================================================================',
    '',
    `DISTRO=${quoteValue(cfg.DISTRO)}`,
    `DISK_TYPE=${quoteValue(cfg.DISK_TYPE)}`,
    `ROOT_SIZE_GB=${Number(cfg.ROOT_SIZE_GB)}`,
    `SWAP_SIZE_GB=${Number(cfg.SWAP_SIZE_GB)}`,
    dataSizeLine,
    `DATA_FS=${quoteValue(cfg.DATA_FS)}`,
    `DATA_MOUNTPOINT=${quoteValue(cfg.DATA_MOUNTPOINT)}`,
    opPctLine,
    `OVERPROVISION_GB=${Number(cfg.OVERPROVISION_GB)}`,
    `SSD_BLKDISCARD=${quoteValue(cfg.SSD_BLKDISCARD)}`,
    '',
    `HOSTNAME=${quoteValue(cfg.HOSTNAME)}`,
    `TIMEZONE=${quoteValue(cfg.TIMEZONE)}`,
    `NET_MODE=${quoteValue(cfg.NET_MODE)}`,
    `STATIC_IP=${quoteValue(cfg.STATIC_IP)}`,
    `STATIC_GW=${quoteValue(cfg.STATIC_GW)}`,
    `STATIC_DNS=${quoteValue(cfg.STATIC_DNS)}`,
    '',
    `SSH_KEYS_FILE=${quoteValue(cfg.SSH_KEYS_FILE)}`,
    `SSH_ALLOW_PASSWORD=${quoteValue(cfg.SSH_ALLOW_PASSWORD)}`,
    `INITIAL_ROOT_PASSWORD=${quoteValue(cfg.INITIAL_ROOT_PASSWORD)}`,
    `ENABLE_FIREWALL=${quoteValue(cfg.ENABLE_FIREWALL)}`,
    '',
    `ENABLE_ZRAM=${quoteValue(cfg.ENABLE_ZRAM)}`,
    `ZRAM_SIZE_MB=${Number(cfg.ZRAM_SIZE_MB)}`,
    `ZRAM_ALGO=${quoteValue(cfg.ZRAM_ALGO)}`,
    `CPU_GOVERNOR=${quoteValue(cfg.CPU_GOVERNOR)}`,
    `JOURNALD_VOLATILE=${quoteValue(cfg.JOURNALD_VOLATILE)}`,
    `ENABLE_FSTRIM_TIMER=${quoteValue(cfg.ENABLE_FSTRIM_TIMER)}`,
    `HDD_SPINDOWN_MINUTES=${Number(cfg.HDD_SPINDOWN_MINUTES)}`,
    `ENABLE_WATCHDOG=${quoteValue(cfg.ENABLE_WATCHDOG)}`,
    '',
    `CONTAINER_RUNTIME=${quoteValue(cfg.CONTAINER_RUNTIME)}`,
    `FILESHARING=${quoteValue(cfg.FILESHARING)}`,
    `INSTALL_KOPIA=${quoteValue(cfg.INSTALL_KOPIA)}`,
    `INSTALL_SMARTMONTOOLS=${quoteValue(cfg.INSTALL_SMARTMONTOOLS)}`,
    `INSTALL_WIREGUARD=${quoteValue(cfg.INSTALL_WIREGUARD)}`,
    `INSTALL_NUT_CLIENT=${quoteValue(cfg.INSTALL_NUT_CLIENT)}`,
    `UNATTENDED_UPGRADES=${quoteValue(cfg.UNATTENDED_UPGRADES)}`,
    `ENABLE_USB_AUTOMOUNT=${quoteValue(cfg.ENABLE_USB_AUTOMOUNT)}`,
    '',
  ];

  return lines.join('\n');
}

function isValidIpv4(ip) {
  if (typeof ip !== 'string') return false;
  const parts = ip.split('.');
  if (parts.length !== 4) return false;
  return parts.every((p) => /^\d{1,3}$/.test(p) && Number(p) >= 0 && Number(p) <= 255 && (p.length === 1 || !p.startsWith('0')));
}

function isValidIpv4Cidr(cidr) {
  if (typeof cidr !== 'string') return false;
  const parts = cidr.split('/');
  if (parts.length !== 2) return false;
  const [ip, prefix] = parts;
  if (!isValidIpv4(ip)) return false;
  if (!/^\d{1,2}$/.test(prefix)) return false;
  const n = Number(prefix);
  return n >= 1 && n <= 32;
}

function hasValidSshPublicKey(content) {
  if (typeof content !== 'string') return false;
  const lines = content.split(/\r?\n/);
  for (const raw of lines) {
    const line = raw.trim();
    if (!line || line.startsWith('#')) continue;
    if (SSH_KEY_PREFIX_RE.test(line)) {
      return true;
    }
  }
  return false;
}

function sanitizeSshKeysText(content) {
  if (typeof content !== 'string') return '';
  return content
    .split(/\r?\n/)
    .map((l) => l.trim())
    .filter((l) => l && !l.startsWith('#'))
    .join('\n')
    .concat('\n');
}

function validateConfig(rawCfg, context = {}) {
  const cfg = { ...getDefaultConfig(), ...(rawCfg || {}) };
  const errors = [];
  const warnings = [];
  const addErr = (field, code, params = {}) => errors.push({ field, code, params });
  const addWarn = (field, code, params = {}) => warnings.push({ field, code, params });

  if (!['debian13', 'alpine324'].includes(cfg.DISTRO)) {
    addErr('DISTRO', 'invalid_distro', { value: cfg.DISTRO });
  }
  if (!['auto', 'ssd', 'hdd'].includes(cfg.DISK_TYPE)) {
    addErr('DISK_TYPE', 'invalid_disk_type', { value: cfg.DISK_TYPE });
  }

  const rootGb = toUint(cfg.ROOT_SIZE_GB);
  if (rootGb === null || rootGb < 4) {
    addErr('ROOT_SIZE_GB', 'root_too_small');
  } else if (rootGb < 10 && cfg.CONTAINER_RUNTIME !== 'none') {
    addWarn('ROOT_SIZE_GB', 'root_tight_for_containers', { value: rootGb });
  }

  const swapGb = toUint(cfg.SWAP_SIZE_GB);
  if (swapGb === null || swapGb > 32) {
    addErr('SWAP_SIZE_GB', 'invalid_swap_gb');
  }

  if (cfg.DATA_SIZE_GB !== 'auto') {
    const dataGb = toUint(cfg.DATA_SIZE_GB);
    if (dataGb === null || dataGb < 1) {
      addErr('DATA_SIZE_GB', 'invalid_data_gb');
    }
  }

  if (!['ext4', 'btrfs', 'none'].includes(cfg.DATA_FS)) {
    addErr('DATA_FS', 'invalid_data_fs', { value: cfg.DATA_FS });
  }

  const mp = String(cfg.DATA_MOUNTPOINT || '');
  if (!mp.startsWith('/') || /[\s"'\\]/.test(mp) || mp.includes('..')) {
    addErr('DATA_MOUNTPOINT', 'invalid_mountpoint');
  } else {
    const normalizedMp = mp.length > 1 ? mp.replace(/\/+$/, '') : mp;
    if (FORBIDDEN_DATA_MOUNTPOINTS.has(normalizedMp)) {
      addErr('DATA_MOUNTPOINT', 'forbidden_system_mountpoint', { path: normalizedMp });
    }
  }

  if (cfg.OVERPROVISION_PCT !== 'auto') {
    const opPct = toUint(cfg.OVERPROVISION_PCT);
    if (opPct === null || opPct > 80) {
      addErr('OVERPROVISION_PCT', 'invalid_op_pct');
    }
  }

  const opGb = toUint(cfg.OVERPROVISION_GB);
  if (opGb === null) {
    addErr('OVERPROVISION_GB', 'invalid_op_gb');
  }

  const spindown = toUint(cfg.HDD_SPINDOWN_MINUTES);
  if (spindown === null || spindown > 330) {
    addErr('HDD_SPINDOWN_MINUTES', 'invalid_spindown');
  } else if (spindown > 0 && cfg.CONTAINER_RUNTIME !== 'none' && cfg.DISK_TYPE !== 'ssd') {
    addWarn('HDD_SPINDOWN_MINUTES', 'spindown_with_containers');
  }

  for (const k of ['SSD_BLKDISCARD', 'ENABLE_FSTRIM_TIMER']) {
    if (!['auto', 'yes', 'no'].includes(cfg[k])) {
      addErr(k, 'invalid_yesno_auto', { key: k });
    }
  }

  for (const k of [
    'SSH_ALLOW_PASSWORD',
    'ENABLE_FIREWALL',
    'ENABLE_ZRAM',
    'JOURNALD_VOLATILE',
    'ENABLE_WATCHDOG',
    'INSTALL_KOPIA',
    'INSTALL_SMARTMONTOOLS',
    'INSTALL_WIREGUARD',
    'INSTALL_NUT_CLIENT',
    'UNATTENDED_UPGRADES',
    'ENABLE_USB_AUTOMOUNT',
  ]) {
    if (!['yes', 'no'].includes(cfg[k])) {
      addErr(k, 'invalid_yesno', { key: k });
    }
  }

  const host = String(cfg.HOSTNAME || '');
  if (!/^[a-zA-Z0-9]([a-zA-Z0-9-]{0,61}[a-zA-Z0-9])?$/.test(host)) {
    addErr('HOSTNAME', 'invalid_hostname');
  }

  const tz = String(cfg.TIMEZONE || '').trim();
  if (!tz || /["'\s]/.test(tz)) {
    addErr('TIMEZONE', 'invalid_timezone');
  }

  if (!['dhcp', 'static'].includes(cfg.NET_MODE)) {
    addErr('NET_MODE', 'invalid_net_mode');
  } else if (cfg.NET_MODE === 'static') {
    if (!isValidIpv4Cidr(String(cfg.STATIC_IP || '').trim())) {
      addErr('STATIC_IP', 'invalid_static_ip');
    }
    if (!isValidIpv4(String(cfg.STATIC_GW || '').trim())) {
      addErr('STATIC_GW', 'invalid_static_gw');
    }
    const dnsTokens = String(cfg.STATIC_DNS || '').trim().split(/\s+/).filter(Boolean);
    if (dnsTokens.length === 0 || !dnsTokens.every(isValidIpv4)) {
      addErr('STATIC_DNS', 'invalid_static_dns');
    }
  }

  const zramMb = toUint(cfg.ZRAM_SIZE_MB);
  if (zramMb === null || zramMb < 64 || zramMb > 2048) {
    addErr('ZRAM_SIZE_MB', 'invalid_zram_size');
  }
  if (!['zstd', 'lz4', 'lzo-rle'].includes(cfg.ZRAM_ALGO)) {
    addErr('ZRAM_ALGO', 'invalid_zram_algo');
  }
  if (!['schedutil', 'ondemand', 'powersave', 'performance'].includes(cfg.CPU_GOVERNOR)) {
    addErr('CPU_GOVERNOR', 'invalid_governor');
  }
  if (!['docker', 'podman', 'none'].includes(cfg.CONTAINER_RUNTIME)) {
    addErr('CONTAINER_RUNTIME', 'invalid_container_runtime');
  }
  if (!['none', 'ksmbd', 'samba'].includes(cfg.FILESHARING)) {
    addErr('FILESHARING', 'invalid_filesharing');
  }

  // Anti-lockout SSH validation
  const sshKeyText = typeof context.sshKeyContent === 'string' ? context.sshKeyContent : '';
  const hasKey = Boolean(context.hasSshKey) || hasValidSshPublicKey(sshKeyText);
  if (sshKeyText.trim().length > 0 && !hasValidSshPublicKey(sshKeyText)) {
    addErr('SSH_KEYS', 'invalid_ssh_key_format');
  }
  if (cfg.SSH_ALLOW_PASSWORD === 'no' && !hasKey) {
    addErr('SSH_KEYS', 'ssh_lockout_no_key');
  }
  if (cfg.SSH_ALLOW_PASSWORD === 'yes') {
    const pwd = String(cfg.INITIAL_ROOT_PASSWORD || '');
    if (pwd.length > 0 && pwd.length < 8) {
      addErr('INITIAL_ROOT_PASSWORD', 'password_too_short');
    }
    if (/[`"\r\n]/.test(pwd)) {
      addErr('INITIAL_ROOT_PASSWORD', 'password_forbidden_chars');
    }
    if (!hasKey && pwd.length === 0) {
      addErr('INITIAL_ROOT_PASSWORD', 'ssh_lockout_no_password_or_key');
    }
    if (!hasKey && pwd.length >= 8) {
      addWarn('SSH_ALLOW_PASSWORD', 'password_only_warn');
    }
  }

  // Stability warnings (never block unless invalid)
  if (cfg.ENABLE_ZRAM === 'no' && (swapGb === 0 || swapGb === null)) {
    addWarn('ENABLE_ZRAM', 'no_swap_no_zram');
  }
  const supportedZram =
    Array.isArray(context.supportedZramAlgos) && context.supportedZramAlgos.length > 0
      ? context.supportedZramAlgos
      : ['lzo-rle', 'lzo'];
  if (
    cfg.ENABLE_ZRAM === 'yes' &&
    ['zstd', 'lz4', 'lzo-rle'].includes(cfg.ZRAM_ALGO) &&
    !supportedZram.includes(cfg.ZRAM_ALGO)
  ) {
    addWarn('ZRAM_ALGO', 'zram_algo_fallback_note', {
      algo: cfg.ZRAM_ALGO,
      fallback: supportedZram.includes('lzo-rle') ? 'lzo-rle' : supportedZram[0],
    });
  }
  if (cfg.DISTRO === 'alpine324' && context.veronaStatic === false) {
    addWarn('DISTRO', 'verona_dynamic_alpine_warn');
  }
  if (cfg.INSTALL_KOPIA === 'yes' && cfg.DISTRO === 'alpine324') {
    addWarn('INSTALL_KOPIA', 'kopia_debian_only_note');
  }
  if (cfg.ENABLE_FIREWALL === 'no') {
    addWarn('ENABLE_FIREWALL', 'firewall_disabled_warn');
  }

  return {
    valid: errors.length === 0,
    errors,
    warnings,
  };
}

module.exports = {
  ALLOWED_KEYS,
  FORBIDDEN_DATA_MOUNTPOINTS,
  getDefaultConfig,
  parseConfigText,
  serializeConfig,
  validateConfig,
  hasValidSshPublicKey,
  sanitizeSshKeysText,
  isValidIpv4,
  isValidIpv4Cidr,
  isStrictUintString,
};
