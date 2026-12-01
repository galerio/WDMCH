import test from 'node:test';
import assert from 'node:assert/strict';
import fs from 'node:fs';
import os from 'node:os';
import path from 'node:path';
import { fileURLToPath } from 'node:url';
import { createRequire } from 'node:module';

const require = createRequire(import.meta.url);
const { I18nManager } = require('../src/core/i18n.js');

const __dirname = path.dirname(fileURLToPath(import.meta.url));
const bundledDir = path.resolve(__dirname, '..', 'locales');

test('loads bundled en and it locales at 100% completeness with galerio credit', () => {
  const mgr = new I18nManager({ bundledDir });
  const list = mgr.getAvailableLocales();
  const en = list.find((l) => l.code === 'en');
  const it = list.find((l) => l.code === 'it');
  assert.ok(en && it);
  assert.equal(en.completenessPct, 100);
  assert.equal(it.completenessPct, 100);
  assert.ok(en.authors.includes('galerio'));
  assert.ok(it.authors.includes('galerio'));
});

test('resolves regional system locale tags and falls back to English for missing keys', () => {
  const tmpUserDir = fs.mkdtempSync(path.join(os.tmpdir(), 'wdmch-i18n-test-'));
  try {
    fs.writeFileSync(
      path.join(tmpUserDir, 'es.json'),
      JSON.stringify({
        _meta: { code: 'es', name: 'Spanish', nativeName: 'Español', authors: ['tester'] },
        app: { title: 'Instalador WDMCH' },
      }),
      'utf8'
    );

    const mgr = new I18nManager({ bundledDir, userDir: tmpUserDir });
    assert.equal(mgr.resolveInitialLocale('it-IT'), 'it');
    assert.equal(mgr.resolveInitialLocale('es_ES'), 'es');
    assert.equal(mgr.resolveInitialLocale('ja-JP'), 'en');

    assert.equal(mgr.t('es', 'app.title'), 'Instalador WDMCH');
    // Unset key falls back seamlessly to English
    assert.equal(mgr.t('es', 'nav.back'), 'Back');
    assert.equal(mgr.t('it', 'app.footerAuthor', { author: 'galerio' }), 'Creato da galerio');
  } finally {
    fs.rmSync(tmpUserDir, { recursive: true, force: true });
  }
});
