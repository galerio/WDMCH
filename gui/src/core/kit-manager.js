'use strict';

const fs = require('node:fs');
const path = require('node:path');
const crypto = require('node:crypto');
const https = require('node:https');
const AdmZip = require('adm-zip');

const EXPECTED_RESCUE_SIZE = 4194304;
const DEFAULT_REPO = 'galerio/WDMCH';
const DEFAULT_STOCK_ZRAM_ALGOS = ['lzo-rle', 'lzo'];

function detectElfLinking(filePath) {
  const unknown = { isElf: false, linking: 'unknown', arch: null };
  if (!filePath || !fs.existsSync(filePath)) {
    return unknown;
  }
  let fd;
  try {
    const stat = fs.statSync(filePath);
    if (!stat.isFile() || stat.size < 52) {
      return unknown;
    }
    fd = fs.openSync(filePath, 'r');
    const ehdr = Buffer.alloc(64);
    const bytesRead = fs.readSync(fd, ehdr, 0, 64, 0);
    if (bytesRead < 52 || ehdr[0] !== 0x7f || ehdr[1] !== 0x45 || ehdr[2] !== 0x4c || ehdr[3] !== 0x46) {
      return unknown;
    }
    const eiClass = ehdr[4];
    const eiData = ehdr[5];
    if ((eiClass !== 1 && eiClass !== 2) || (eiData !== 1 && eiData !== 2)) {
      return unknown;
    }
    const le = eiData === 1;
    const readU16 = (buf, off) => (le ? buf.readUInt16LE(off) : buf.readUInt16BE(off));
    const readU32 = (buf, off) => (le ? buf.readUInt32LE(off) : buf.readUInt32BE(off));
    const readU64 = (buf, off) => (le ? Number(buf.readBigUInt64LE(off)) : Number(buf.readBigUInt64BE(off)));

    const eMachine = readU16(ehdr, 18);
    const archMap = { 183: 'arm64', 62: 'x86_64', 40: 'arm' };
    const arch = archMap[eMachine] || null;

    let ePhoff;
    let ePhentsize;
    let ePhnum;
    if (eiClass === 2) {
      if (bytesRead < 64) return unknown;
      ePhoff = readU64(ehdr, 32);
      ePhentsize = readU16(ehdr, 54);
      ePhnum = readU16(ehdr, 56);
    } else {
      ePhoff = readU32(ehdr, 28);
      ePhentsize = readU16(ehdr, 42);
      ePhnum = readU16(ehdr, 44);
    }

    if (ePhnum === 0 || ePhentsize < 4 || !Number.isSafeInteger(ePhoff) || ePhoff < 0) {
      return { isElf: true, linking: 'static', arch };
    }

    const maxHeaders = Math.min(ePhnum, 64);
    const phBuf = Buffer.alloc(ePhentsize);
    for (let i = 0; i < maxHeaders; i += 1) {
      const offset = ePhoff + i * ePhentsize;
      if (offset + 4 > stat.size) break;
      const n = fs.readSync(fd, phBuf, 0, ePhentsize, offset);
      if (n < 4) break;
      const pType = readU32(phBuf, 0);
      if (pType === 3) {
        return { isElf: true, linking: 'dynamic', arch };
      }
    }
    return { isElf: true, linking: 'static', arch };
  } catch {
    return unknown;
  } finally {
    if (fd !== undefined) {
      try {
        fs.closeSync(fd);
      } catch {
        // Ignore close error
      }
    }
  }
}

function summarizeKitMetadata({ manifest = null, hasDebian13 = false, hasAlpine324 = false, veronaElf = null } = {}) {
  const hasManifest = Boolean(manifest && typeof manifest === 'object');
  const kernelTag = hasManifest && manifest.kernel_tag ? String(manifest.kernel_tag) : null;
  const kernelRelease =
    hasManifest && manifest.kernel_release
      ? String(manifest.kernel_release)
      : kernelTag
        ? kernelTag.replace(/^v/, '')
        : null;
  const kernelCommitShort = hasManifest && manifest.kernel_commit ? String(manifest.kernel_commit).slice(0, 12) : null;
  const veronaTag = hasManifest && manifest.verona_tag ? String(manifest.verona_tag) : null;

  let veronaLinking = 'unknown';
  if (veronaElf?.isElf && (veronaElf.linking === 'static' || veronaElf.linking === 'dynamic')) {
    veronaLinking = veronaElf.linking;
  } else if (hasManifest && manifest.verona_linking) {
    veronaLinking = String(manifest.verona_linking);
  } else if (hasManifest && typeof manifest.verona_static === 'boolean') {
    veronaLinking = manifest.verona_static ? 'static' : 'dynamic';
  }

  const veronaStatic =
    veronaLinking === 'static'
      ? true
      : veronaLinking === 'dynamic'
        ? false
        : hasManifest && typeof manifest.verona_static === 'boolean'
          ? manifest.verona_static
          : null;
  const veronaArch = veronaElf?.arch || (hasManifest && manifest.verona_arch ? String(manifest.verona_arch) : null);

  const debianSuite = hasDebian13 ? (hasManifest && manifest.debian_suite ? String(manifest.debian_suite) : 'trixie') : null;
  const alpineRelease = hasAlpine324
    ? hasManifest && manifest.alpine_release
      ? String(manifest.alpine_release)
      : '3.24'
    : null;

  const zramAlgorithmsExplicit = Boolean(
    hasManifest && Array.isArray(manifest.zram_algorithms) && manifest.zram_algorithms.length > 0
  );
  const zramAlgorithms = zramAlgorithmsExplicit
    ? manifest.zram_algorithms.map((a) => String(a))
    : [...DEFAULT_STOCK_ZRAM_ALGOS];

  return {
    hasManifest,
    kernelTag,
    kernelRelease,
    kernelCommitShort,
    veronaTag,
    veronaArch,
    veronaLinking,
    veronaStatic,
    debianSuite,
    alpineRelease,
    zramAlgorithms,
    zramAlgorithmsExplicit,
  };
}

function inspectKit(kitDir) {
  if (!kitDir || !fs.existsSync(kitDir)) {
    return { ready: false, kitDir, reason: 'missing' };
  }
  const required = [
    'sata.uImage',
    'rescue.sata.dtb',
    'rescue.root.sata.cpio.gz_pad.img',
    'SHA256SUMS',
    'payload/sataboot-rootfs.bin',
    'payload/modules.tar.xz',
    'payload/verona-tool',
  ];
  for (const rel of required) {
    const fp = path.join(kitDir, rel);
    if (!fs.existsSync(fp) || fs.statSync(fp).size === 0) {
      return { ready: false, kitDir, reason: 'incomplete', missingFile: rel };
    }
  }
  const rescueSize = fs.statSync(path.join(kitDir, 'rescue.root.sata.cpio.gz_pad.img')).size;
  if (rescueSize !== EXPECTED_RESCUE_SIZE) {
    return { ready: false, kitDir, reason: 'bad_rescue_size', rescueSize };
  }

  let manifest = null;
  const manifestPath = path.join(kitDir, 'manifest.json');
  if (fs.existsSync(manifestPath)) {
    try {
      manifest = JSON.parse(fs.readFileSync(manifestPath, 'utf8'));
    } catch {
      manifest = null;
    }
  }

  const hasDebian13 = fs.existsSync(path.join(kitDir, 'payload/rootfs/debian13-arm64.tar.xz'));
  const hasAlpine324 = fs.existsSync(path.join(kitDir, 'payload/rootfs/alpine324-arm64.tar.xz'));
  const veronaElf = detectElfLinking(path.join(kitDir, 'payload', 'verona-tool'));
  const kitMeta = summarizeKitMetadata({
    manifest,
    hasDebian13,
    hasAlpine324,
    veronaElf,
  });

  return {
    ready: true,
    kitDir,
    manifest,
    hasDebian13,
    hasAlpine324,
    kitMeta,
  };
}

function sha256File(filePath) {
  return new Promise((resolve, reject) => {
    const hash = crypto.createHash('sha256');
    const stream = fs.createReadStream(filePath);
    stream.on('data', (chunk) => hash.update(chunk));
    stream.on('end', () => resolve(hash.digest('hex').toLowerCase()));
    stream.on('error', reject);
  });
}

function httpsGetBufferOrFile(url, { destPath = null, onProgress = null, signal = null, maxRedirects = 5 } = {}) {
  return new Promise((resolve, reject) => {
    if (signal?.aborted) {
      reject(new Error('Aborted'));
      return;
    }
    const req = https.get(
      url,
      {
        headers: {
          Accept: 'application/vnd.github+json',
          'User-Agent': 'WDMCH-Installer-GUI',
        },
      },
      (res) => {
        if (res.statusCode >= 300 && res.statusCode < 400 && res.headers.location && maxRedirects > 0) {
          res.resume();
          resolve(
            httpsGetBufferOrFile(res.headers.location, {
              destPath,
              onProgress,
              signal,
              maxRedirects: maxRedirects - 1,
            })
          );
          return;
        }
        if (res.statusCode < 200 || res.statusCode >= 300) {
          res.resume();
          reject(new Error(`HTTP ${res.statusCode} while fetching ${url}`));
          return;
        }
        const totalBytes = Number(res.headers['content-length'] || 0);
        let receivedBytes = 0;

        if (destPath) {
          const out = fs.createWriteStream(destPath);
          res.on('data', (chunk) => {
            receivedBytes += chunk.length;
            if (onProgress) {
              const percent = totalBytes > 0 ? Math.min(100, Math.round((receivedBytes / totalBytes) * 100)) : null;
              onProgress({ receivedBytes, totalBytes, percent });
            }
          });
          res.pipe(out);
          out.on('finish', () => resolve({ filePath: destPath, totalBytes: receivedBytes }));
          out.on('error', reject);
          res.on('error', reject);
        } else {
          const chunks = [];
          res.on('data', (chunk) => {
            chunks.push(chunk);
          });
          res.on('end', () => resolve(Buffer.concat(chunks)));
          res.on('error', reject);
        }
      }
    );
    req.on('error', reject);
    if (signal) {
      const onAbort = () => {
        req.destroy(new Error('Aborted'));
      };
      signal.addEventListener('abort', onAbort, { once: true });
      req.on('close', () => signal.removeEventListener('abort', onAbort));
    }
  });
}

async function verifySha256SumsFile(baseDir, sumsFilePath, { onlyFiles = null } = {}) {
  const baseResolved = path.resolve(baseDir);
  const wantedSet = Array.isArray(onlyFiles)
    ? new Set(onlyFiles.map((f) => String(f).trim().replace(/^\.\//, '').replace(/\\/g, '/')))
    : null;
  const verifiedSet = new Set();
  let verifiedCount = 0;

  const content = fs.readFileSync(sumsFilePath, 'utf8');
  for (const rawLine of content.split(/\r?\n/)) {
    const line = rawLine.trim();
    if (!line) continue;
    const m = line.match(/^([0-9a-fA-F]{64})\s+\*?(.+)$/);
    if (!m) continue;
    const expected = m[1].toLowerCase();
    const relRaw = m[2].trim();
    const relNorm = relRaw.replace(/^\.\//, '').replace(/\\/g, '/');

    if (wantedSet && !wantedSet.has(relNorm)) {
      continue;
    }

    if (relNorm.includes('\0') || path.isAbsolute(relRaw) || /^[a-zA-Z]:/.test(relRaw)) {
      throw new Error(`Unsafe path in SHA256SUMS: ${relRaw}`);
    }
    const fp = path.resolve(baseResolved, ...relNorm.split('/').filter(Boolean));
    const relCheck = path.relative(baseResolved, fp);
    if (!relCheck || relCheck === '..' || relCheck.startsWith(`..${path.sep}`) || path.isAbsolute(relCheck)) {
      throw new Error(`Path traversal detected in SHA256SUMS: ${relRaw}`);
    }
    if (!fs.existsSync(fp)) {
      throw new Error(`Missing file listed in SHA256SUMS: ${relRaw}`);
    }
    const actual = await sha256File(fp);
    if (actual !== expected) {
      throw new Error(`SHA-256 mismatch for ${relRaw}: expected ${expected}, got ${actual}`);
    }
    verifiedCount += 1;
    if (wantedSet) {
      verifiedSet.add(relNorm);
    }
  }

  if (wantedSet) {
    for (const reqFile of wantedSet) {
      if (!verifiedSet.has(reqFile)) {
        throw new Error(`Missing required entry in SHA256SUMS: ${reqFile}`);
      }
    }
  } else if (verifiedCount === 0) {
    throw new Error('SHA256SUMS contains no valid checksum entries');
  }
}

function extractZipSafely(zipPath, destDir) {
  const destResolved = path.resolve(destDir);
  const zip = new AdmZip(zipPath);
  for (const entry of zip.getEntries()) {
    const entryName = String(entry.entryName || '');
    if (!entryName || entryName.includes('\0') || path.isAbsolute(entryName) || /^[a-zA-Z]:/.test(entryName)) {
      throw new Error(`Unsafe zip entry path: ${entryName}`);
    }
    const targetPath = path.resolve(destResolved, ...entryName.split(/[\\/]+/).filter(Boolean));
    const relCheck = path.relative(destResolved, targetPath);
    if (relCheck === '..' || relCheck.startsWith(`..${path.sep}`) || path.isAbsolute(relCheck)) {
      throw new Error(`Zip-slip path traversal detected in archive entry: ${entryName}`);
    }
  }
  zip.extractAllTo(destResolved, true);
}

async function ensureKit({ destDir, tag = '', repo = DEFAULT_REPO, onProgress = null, signal = null }) {
  const existing = inspectKit(destDir);
  if (existing.ready) {
    return existing;
  }

  const emit = (payload) => {
    if (typeof onProgress === 'function') onProgress(payload);
  };

  emit({ stage: 'query', percent: 5 });
  const apiUrl = tag
    ? `https://api.github.com/repos/${repo}/releases/tags/${encodeURIComponent(tag)}`
    : `https://api.github.com/repos/${repo}/releases?per_page=10`;

  const metaBuf = await httpsGetBufferOrFile(apiUrl, { signal });
  const parsed = JSON.parse(metaBuf.toString('utf8'));
  const releases = Array.isArray(parsed) ? parsed : [parsed];

  let chosen = null;
  let zipAsset = null;
  let sumsAsset = null;
  for (const rel of releases) {
    if (rel.draft) continue;
    const assets = Array.isArray(rel.assets) ? rel.assets : [];
    const za = assets.find((a) => String(a.name || '').startsWith('wdmch-usb-kit-') && String(a.name).endsWith('.zip'));
    if (za) {
      chosen = rel;
      zipAsset = za;
      sumsAsset = assets.find((a) => a.name === 'SHA256SUMS') || null;
      break;
    }
  }

  if (!zipAsset) {
    throw new Error(`No published WDMCH release with wdmch-usb-kit-*.zip found on ${repo}`);
  }

  const parentDir = path.dirname(destDir);
  fs.mkdirSync(parentDir, { recursive: true });
  const tmpDir = fs.mkdtempSync(path.join(parentDir, '.wdmch-kit-tmp-'));

  try {
    const zipPath = path.join(tmpDir, zipAsset.name);
    emit({ stage: 'download', tag: chosen.tag_name, asset: zipAsset.name, percent: 10 });
    await httpsGetBufferOrFile(zipAsset.browser_download_url, {
      destPath: zipPath,
      signal,
      onProgress: ({ percent, receivedBytes, totalBytes }) => {
        emit({
          stage: 'download',
          tag: chosen.tag_name,
          asset: zipAsset.name,
          percent: percent !== null ? 10 + Math.round(percent * 0.65) : null,
          receivedBytes,
          totalBytes,
        });
      },
    });

    if (sumsAsset) {
      emit({ stage: 'verify', percent: 78 });
      const sumsPath = path.join(tmpDir, 'SHA256SUMS');
      await httpsGetBufferOrFile(sumsAsset.browser_download_url, { destPath: sumsPath, signal });
      await verifySha256SumsFile(tmpDir, sumsPath, { onlyFiles: [zipAsset.name] });
    }

    emit({ stage: 'extract', percent: 85 });
    const stageDir = path.join(tmpDir, 'extracted');
    fs.mkdirSync(stageDir, { recursive: true });
    extractZipSafely(zipPath, stageDir);

    const rescuePath = path.join(stageDir, 'rescue.root.sata.cpio.gz_pad.img');
    if (!fs.existsSync(rescuePath) || fs.statSync(rescuePath).size !== EXPECTED_RESCUE_SIZE) {
      throw new Error('Extracted rescue.root.sata.cpio.gz_pad.img failed exact 4,194,304-byte contract');
    }

    emit({ stage: 'verify', percent: 94 });
    await verifySha256SumsFile(stageDir, path.join(stageDir, 'SHA256SUMS'));

    if (fs.existsSync(destDir)) {
      fs.rmSync(destDir, { recursive: true, force: true });
    }
    fs.renameSync(stageDir, destDir);
    emit({ stage: 'ready', tag: chosen.tag_name, percent: 100 });
    return inspectKit(destDir);
  } finally {
    fs.rmSync(tmpDir, { recursive: true, force: true });
  }
}

module.exports = {
  EXPECTED_RESCUE_SIZE,
  DEFAULT_REPO,
  DEFAULT_STOCK_ZRAM_ALGOS,
  detectElfLinking,
  summarizeKitMetadata,
  inspectKit,
  ensureKit,
  verifySha256SumsFile,
  extractZipSafely,
};
