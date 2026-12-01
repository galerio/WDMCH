#!/usr/bin/env node
import fs from 'node:fs';
import path from 'node:path';
import { fileURLToPath } from 'node:url';
import { createRequire } from 'node:module';

const require = createRequire(import.meta.url);
const { flattenKeys } = require('../src/core/i18n.js');

const __dirname = path.dirname(fileURLToPath(import.meta.url));
const localesDir = path.resolve(__dirname, '..', 'locales');
const enPath = path.join(localesDir, 'en.json');

if (!fs.existsSync(enPath)) {
  console.error('ERROR: Missing reference locale en.json');
  process.exit(1);
}

function extractPlaceholders(str) {
  const set = new Set();
  const re = /\{([a-zA-Z0-9_]+)\}/g;
  let m;
  while ((m = re.exec(str)) !== null) {
    set.add(m[1]);
  }
  return set;
}

const enData = JSON.parse(fs.readFileSync(enPath, 'utf8'));
const enFlat = flattenKeys(enData);
const enKeys = Object.keys(enFlat).sort();

const files = fs.readdirSync(localesDir).filter((f) => f.endsWith('.json')).sort();
let hasErrors = false;

for (const file of files) {
  const fp = path.join(localesDir, file);
  let data;
  try {
    data = JSON.parse(fs.readFileSync(fp, 'utf8'));
  } catch (err) {
    console.error(`FAIL ${file}: invalid JSON (${err.message})`);
    hasErrors = true;
    continue;
  }

  const meta = data._meta;
  if (!meta || !meta.code || !meta.name || !meta.nativeName || !Array.isArray(meta.authors) || meta.authors.length === 0) {
    console.error(`FAIL ${file}: _meta must include code, name, nativeName, and non-empty authors array`);
    hasErrors = true;
  }
  if (`${meta?.code}.json` !== file) {
    console.error(`FAIL ${file}: _meta.code "${meta?.code}" must match filename`);
    hasErrors = true;
  }

  const flat = flattenKeys(data);
  const keys = Object.keys(flat).sort();
  const missing = enKeys.filter((k) => !(k in flat) || flat[k].trim() === '');
  const extra = keys.filter((k) => !(k in enFlat));

  if (missing.length > 0) {
    console.error(`FAIL ${file}: missing ${missing.length} key(s): ${missing.slice(0, 10).join(', ')}`);
    hasErrors = true;
  }
  if (extra.length > 0) {
    console.error(`FAIL ${file}: unknown/orphan key(s): ${extra.slice(0, 10).join(', ')}`);
    hasErrors = true;
  }

  for (const k of enKeys) {
    if (!(k in flat)) continue;
    const expectedVars = extractPlaceholders(enFlat[k]);
    const actualVars = extractPlaceholders(flat[k]);
    for (const v of expectedVars) {
      if (!actualVars.has(v)) {
        console.error(`FAIL ${file}: key "${k}" is missing placeholder {${v}}`);
        hasErrors = true;
      }
    }
    for (const v of actualVars) {
      if (!expectedVars.has(v)) {
        console.error(`FAIL ${file}: key "${k}" has unexpected placeholder {${v}}`);
        hasErrors = true;
      }
    }
  }

  if (!hasErrors) {
    console.log(`PASS ${file}: ${keys.length}/${enKeys.length} keys verified (authors: ${meta.authors.join(', ')})`);
  }
}

if (hasErrors) {
  process.exit(1);
}
console.log(`All ${files.length} locale file(s) passed validation.`);
