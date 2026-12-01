'use strict';

const fs = require('node:fs');
const path = require('node:path');
const crypto = require('node:crypto');
const https = require('node:https');
const AdmZip = require('adm-zip');

const EXPECTED_RESCUE_SIZE = 4194304;
const DEFAULT_REPO = 'galerio/WDMCH';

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

  return {
    ready: true,
    kitDir,
    manifest,
    hasDebian13: fs.existsSync(path.join(kitDir, 'payload/rootfs/debian13-arm64.tar.xz')),
    hasAlpine324: fs.existsSync(path.join(kitDir, 'payload/rootfs/alpine324-arm64.tar.xz')),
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

async function verifySha256SumsFile(baseDir, sumsFilePath) {
  const content = fs.readFileSync(sumsFilePath, 'utf8');
  for (const rawLine of content.split(/\r?\n/)) {
    const line = rawLine.trim();
    if (!line) continue;
    const m = line.match(/^([0-9a-fA-F]{64})\s+\*?(.+)$/);
    if (!m) continue;
    const expected = m[1].toLowerCase();
    const rel = m[2].trim();
    const fp = path.join(baseDir, ...rel.split('/'));
    if (!fs.existsSync(fp)) {
      throw new Error(`Missing file listed in SHA256SUMS: ${rel}`);
    }
    const actual = await sha256File(fp);
    if (actual !== expected) {
      throw new Error(`SHA-256 mismatch for ${rel}: expected ${expected}, got ${actual}`);
    }
  }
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
      await verifySha256SumsFile(tmpDir, sumsPath);
    }

    emit({ stage: 'extract', percent: 85 });
    const stageDir = path.join(tmpDir, 'extracted');
    fs.mkdirSync(stageDir, { recursive: true });
    const zip = new AdmZip(zipPath);
    zip.extractAllTo(stageDir, true);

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
  inspectKit,
  ensureKit,
  verifySha256SumsFile,
};
