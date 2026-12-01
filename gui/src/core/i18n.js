'use strict';

const fs = require('node:fs');
const path = require('node:path');

function flattenKeys(obj, prefix = '', out = {}) {
  if (!obj || typeof obj !== 'object') {
    return out;
  }
  if (Array.isArray(obj)) {
    obj.forEach((item, idx) => {
      const full = `${prefix}[${idx}]`;
      if (typeof item === 'string') {
        out[full] = item;
      } else if (item && typeof item === 'object') {
        flattenKeys(item, full, out);
      }
    });
    return out;
  }
  for (const [k, v] of Object.entries(obj)) {
    if (k === '_meta') continue;
    const full = prefix ? `${prefix}.${k}` : k;
    if (v && typeof v === 'object') {
      flattenKeys(v, full, out);
    } else if (typeof v === 'string') {
      out[full] = v;
    }
  }
  return out;
}

function getNestedValue(obj, dottedKey) {
  if (!obj || typeof dottedKey !== 'string') return undefined;
  const parts = dottedKey.split('.');
  let cur = obj;
  for (const p of parts) {
    if (!cur || typeof cur !== 'object' || !(p in cur)) {
      return undefined;
    }
    cur = cur[p];
  }
  return typeof cur === 'string' ? cur : undefined;
}

function interpolate(str, params = {}) {
  return str.replace(/\{([a-zA-Z0-9_]+)\}/g, (match, name) => {
    return Object.prototype.hasOwnProperty.call(params, name) ? String(params[name]) : match;
  });
}

function loadLocaleDir(dirPath, isCustom, targetMap) {
  if (!dirPath || !fs.existsSync(dirPath)) return;
  const entries = fs.readdirSync(dirPath, { withFileTypes: true });
  for (const entry of entries) {
    if (!entry.isFile() || !entry.name.endsWith('.json')) continue;
    const fullPath = path.join(dirPath, entry.name);
    try {
      const raw = fs.readFileSync(fullPath, 'utf8');
      const data = JSON.parse(raw);
      const code = String(data?._meta?.code || entry.name.replace(/\.json$/i, '')).trim();
      if (!code) continue;
      targetMap.set(code, {
        code,
        data,
        flat: flattenKeys(data),
        meta: {
          code,
          name: String(data?._meta?.name || code),
          nativeName: String(data?._meta?.nativeName || data?._meta?.name || code),
          authors: Array.isArray(data?._meta?.authors) ? data._meta.authors.map(String) : [],
          version: String(data?._meta?.version || '1.0'),
        },
        isCustom,
        filePath: fullPath,
      });
    } catch {
      // Ignore malformed custom JSON files cleanly without crashing the app
    }
  }
}

class I18nManager {
  constructor({ bundledDir, userDir = null } = {}) {
    this.bundledDir = bundledDir;
    this.userDir = userDir;
    this.locales = new Map();
    this.reload();
  }

  reload() {
    this.locales.clear();
    loadLocaleDir(this.bundledDir, false, this.locales);
    if (this.userDir) {
      loadLocaleDir(this.userDir, true, this.locales);
    }
  }

  getReferenceKeys() {
    const en = this.locales.get('en');
    return en ? Object.keys(en.flat) : [];
  }

  getAvailableLocales() {
    const refKeys = this.getReferenceKeys();
    const refCount = refKeys.length || 1;
    const list = [];
    for (const loc of this.locales.values()) {
      let translated = 0;
      for (const k of refKeys) {
        if (Object.prototype.hasOwnProperty.call(loc.flat, k) && loc.flat[k].length > 0) {
          translated += 1;
        }
      }
      const completenessPct = loc.code === 'en' ? 100 : Math.round((translated / refCount) * 100);
      list.push({
        code: loc.code,
        name: loc.meta.name,
        nativeName: loc.meta.nativeName,
        authors: loc.meta.authors,
        version: loc.meta.version,
        completenessPct,
        isCustom: loc.isCustom,
        filePath: loc.filePath,
      });
    }
    list.sort((a, b) => {
      if (a.code === 'en') return -1;
      if (b.code === 'en') return 1;
      return a.nativeName.localeCompare(b.nativeName);
    });
    return list;
  }

  resolveInitialLocale(systemLocale = 'en') {
    const raw = String(systemLocale || 'en').trim().replace('_', '-');
    if (this.locales.has(raw)) return raw;
    const lower = raw.toLowerCase();
    for (const code of this.locales.keys()) {
      if (code.toLowerCase() === lower) return code;
    }
    const base = lower.split('-')[0];
    for (const code of this.locales.keys()) {
      if (code.toLowerCase() === base) return code;
    }
    return this.locales.has('en') ? 'en' : Array.from(this.locales.keys())[0] || 'en';
  }

  getMergedBundle(code) {
    const en = this.locales.get('en')?.data || {};
    const selected = this.locales.get(code)?.data;
    if (!selected || code === 'en') {
      return en;
    }
    const deepMerge = (base, override) => {
      const result = { ...base };
      for (const [k, v] of Object.entries(override)) {
        if (k === '_meta') {
          result._meta = v;
        } else if (v && typeof v === 'object' && !Array.isArray(v) && base[k] && typeof base[k] === 'object') {
          result[k] = deepMerge(base[k], v);
        } else if (v !== undefined && v !== null) {
          result[k] = v;
        }
      }
      return result;
    };
    return deepMerge(en, selected);
  }

  t(code, key, params = {}) {
    const loc = this.locales.get(code);
    const en = this.locales.get('en');
    const raw =
      (loc && getNestedValue(loc.data, key)) ??
      (en && getNestedValue(en.data, key)) ??
      key;
    return interpolate(String(raw), params);
  }

  exportEnglishTemplate(destPath) {
    const en = this.locales.get('en');
    if (!en) {
      throw new Error('Bundled en.json not found');
    }
    const clone = JSON.parse(JSON.stringify(en.data));
    clone._meta = {
      code: 'xx',
      name: 'Your Language Name (English)',
      nativeName: 'Nome nella tua lingua',
      authors: ['your-github-username'],
      version: '1.0',
    };
    fs.mkdirSync(path.dirname(destPath), { recursive: true });
    fs.writeFileSync(destPath, `${JSON.stringify(clone, null, 2)}\n`, 'utf8');
    return destPath;
  }
}

module.exports = {
  I18nManager,
  flattenKeys,
  getNestedValue,
  interpolate,
};
