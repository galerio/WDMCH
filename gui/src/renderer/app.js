'use strict';

const state = {
  appInfo: null,
  envInfo: null,
  kitStatus: null,
  locales: [],
  localeCode: 'en',
  bundle: {},
  theme: 'dark',
  step: 1,
  mode: null, // 'usb' | 'direct'
  disks: [],
  selectedDiskId: null,
  usbWriteMode: 'format', // 'keep' | 'format'
  storageManual: false,
  previewSizeGiB: 128,
  config: null,
  sshKeyContent: '',
  passwordConfirm: '',
  validation: { valid: false, errors: [], warnings: [] },
  layout: null,
  layoutReqSeq: 0,
  disksScannedForMode: null,
  dryRunPassedSignature: null,
  kitTooltipOpen: false,
  scanning: false,
  running: false,
  unsubLog: null,
  unsubProgress: null,
};

function $(id) {
  return document.getElementById(id);
}

function t(key, params = {}) {
  const parts = String(key).split('.');
  let cur = state.bundle;
  for (const p of parts) {
    if (!cur || typeof cur !== 'object' || !(p in cur)) {
      cur = undefined;
      break;
    }
    cur = cur[p];
  }
  const str = typeof cur === 'string' ? cur : key;
  return str.replace(/\{([a-zA-Z0-9_]+)\}/g, (m, name) =>
    Object.prototype.hasOwnProperty.call(params, name) ? String(params[name]) : m
  );
}

function getArrayTranslation(key) {
  const parts = String(key).split('.');
  let cur = state.bundle;
  for (const p of parts) {
    if (!cur || typeof cur !== 'object' || !(p in cur)) return [];
    cur = cur[p];
  }
  return Array.isArray(cur) ? cur : [];
}

function updateThemeButton() {
  const btn = $('btn-theme');
  if (!btn) return;
  const label = state.theme === 'dark' ? t('app.themeLight') : t('app.themeDark');
  btn.textContent = state.theme === 'dark' ? '☀️' : '🌙';
  btn.title = label;
  btn.setAttribute('aria-label', label);
}

function applyI18nToDom() {
  document.documentElement.lang = state.localeCode;
  document.title = t('app.title');
  for (const el of document.querySelectorAll('[data-i18n]')) {
    const key = el.getAttribute('data-i18n');
    el.textContent = t(key);
  }
  const pasteBox = $('cfg-ssh-keys');
  if (pasteBox) {
    pasteBox.placeholder = t('step3.access.pasteKeyPlaceholder');
  }
  const detectedSel = $('ssh-detected-select');
  if (detectedSel) {
    const detLabel = t('step3.access.detectedKeys');
    detectedSel.title = detLabel;
    detectedSel.setAttribute('aria-label', detLabel);
  }
  updateThemeButton();
  if (state.appInfo) {
    $('link-author').textContent = t('app.footerAuthor', { author: state.appInfo.author });
  }
  renderKitBar();
  updateZramAlgoNote();
  updateScanPillText();
  renderStep2();
  renderValidation();
  renderPartitionViz();
  if (state.step === 4) renderStep4();
}

async function loadLocale(code) {
  const res = await window.wdmch.i18n.getBundle(code);
  state.localeCode = res.code;
  state.bundle = res.bundle;
  try {
    localStorage.setItem('wdmch_locale', code);
  } catch {
    // Ignore storage unavailability
  }
  applyI18nToDom();
}

async function refreshLocaleList(selectedCode = null) {
  const info = await window.wdmch.i18n.list();
  state.locales = info.locales;
  const select = $('lang-select');
  select.innerHTML = '';
  for (const loc of state.locales) {
    const opt = document.createElement('option');
    opt.value = loc.code;
    opt.textContent = `${loc.nativeName} (${loc.code.toUpperCase()})`;
    select.appendChild(opt);
  }
  let target = selectedCode || state.localeCode || info.initialCode;
  try {
    const saved = localStorage.getItem('wdmch_locale');
    if (!selectedCode && saved && state.locales.some((l) => l.code === saved)) {
      target = saved;
    }
  } catch {
    // Ignore
  }
  if (!state.locales.some((l) => l.code === target)) {
    target = info.initialCode;
  }
  select.value = target;
  await loadLocale(target);
}

function appendKitMetaRow(container, label, value) {
  const row = document.createElement('div');
  row.className = 'kit-meta-row';
  const lblEl = document.createElement('span');
  lblEl.className = 'kit-meta-label';
  lblEl.textContent = label;
  const valEl = document.createElement('span');
  valEl.className = 'kit-meta-val';
  valEl.textContent = value;
  row.append(lblEl, valEl);
  container.appendChild(row);
}

function renderKitManifestDetails() {
  const box = $('kit-manifest-details');
  if (!box) return;
  box.innerHTML = '';

  if (!state.kitStatus?.ready) {
    const p = document.createElement('p');
    p.className = 'muted';
    p.textContent = t('step1.kitBar.metaNotDownloaded');
    box.appendChild(p);
    return;
  }

  const meta = state.kitStatus.kitMeta || {};
  const heading = document.createElement('div');
  heading.className = 'kit-meta-title';
  heading.textContent = t('step1.kitBar.metaHeading');
  box.appendChild(heading);

  const kernelParts = [];
  if (meta.kernelRelease) kernelParts.push(meta.kernelRelease);
  if (meta.kernelTag && meta.kernelTag !== `v${meta.kernelRelease}`) kernelParts.push(meta.kernelTag);
  if (meta.kernelCommitShort) kernelParts.push(`@${meta.kernelCommitShort}`);
  appendKitMetaRow(
    box,
    t('step1.kitBar.metaKernel'),
    kernelParts.length > 0 ? kernelParts.join(' · ') : t('step1.kitBar.metaUnknown')
  );

  const linkLabel =
    meta.veronaLinking === 'static'
      ? t('step1.kitBar.metaStatic')
      : meta.veronaLinking === 'dynamic'
        ? t('step1.kitBar.metaDynamic')
        : t('step1.kitBar.metaUnknown');
  const veronaParts = [meta.veronaTag || 'verona-tool', linkLabel];
  if (meta.veronaArch) veronaParts.push(meta.veronaArch);
  appendKitMetaRow(box, t('step1.kitBar.metaVerona'), veronaParts.join(' · '));

  const rootfsParts = [];
  if (state.kitStatus.hasDebian13) rootfsParts.push(`Debian 13 (${meta.debianSuite || 'trixie'})`);
  if (state.kitStatus.hasAlpine324) rootfsParts.push(`Alpine ${meta.alpineRelease || '3.24'}`);
  appendKitMetaRow(
    box,
    t('step1.kitBar.metaRootfs'),
    rootfsParts.length > 0 ? rootfsParts.join(', ') : t('step1.kitBar.metaNone')
  );

  const algos = Array.isArray(meta.zramAlgorithms) && meta.zramAlgorithms.length > 0 ? meta.zramAlgorithms : ['lzo-rle', 'lzo'];
  appendKitMetaRow(box, t('step1.kitBar.metaZram'), algos.join(', '));

  if (!meta.hasManifest) {
    const warn = document.createElement('p');
    warn.className = 'kit-meta-warn';
    warn.textContent = t('step1.kitBar.metaNoManifest');
    box.appendChild(warn);
  }
}

function getSupportedZramAlgos() {
  const algos = state.kitStatus?.ready ? state.kitStatus?.kitMeta?.zramAlgorithms : null;
  return Array.isArray(algos) && algos.length > 0 ? algos : ['lzo-rle', 'lzo'];
}

function updateZramAlgoNote() {
  const noteEl = $('zram-algo-note');
  if (!state.config) return;
  const supported = getSupportedZramAlgos();
  const zstdOpt = document.querySelector('#cfg-zram-algo option[value="zstd"]');
  if (zstdOpt) {
    zstdOpt.textContent = supported.includes('zstd')
      ? t('step3.advanced.zramAlgoSupported', { algo: 'zstd' })
      : t('step3.advanced.zramAlgoZstd');
  }
  const lz4Opt = document.querySelector('#cfg-zram-algo option[value="lz4"]');
  if (lz4Opt) {
    lz4Opt.textContent = supported.includes('lz4')
      ? t('step3.advanced.zramAlgoSupported', { algo: 'lz4' })
      : t('step3.advanced.zramAlgoLz4');
  }
  if (!noteEl) return;
  const algo = state.config.ZRAM_ALGO;
  if (state.config.ENABLE_ZRAM === 'yes' && algo && !supported.includes(algo)) {
    const fallback = supported.includes('lzo-rle') ? 'lzo-rle' : supported[0];
    noteEl.textContent = t('step3.advanced.zramAlgoFallbackHint', { algo, fallback });
    noteEl.classList.remove('hidden');
  } else {
    noteEl.textContent = '';
    noteEl.classList.add('hidden');
  }
}

function renderKitBar() {
  const el = $('kit-status-text');
  if (!el) return;
  const infoBtn = $('btn-kit-info');
  if (infoBtn) {
    infoBtn.title = t('step1.kitBar.tooltipBtn');
    infoBtn.setAttribute('aria-label', t('step1.kitBar.tooltipBtn'));
  }
  const resetBtn = $('btn-reset-kit');
  if (resetBtn) {
    resetBtn.classList.toggle('hidden', !state.kitStatus?.isCustom);
  }
  if (state.kitStatus?.ready) {
    const meta = state.kitStatus.kitMeta || {};
    const tag = meta.kernelTag || (meta.kernelRelease ? `v${meta.kernelRelease}` : '');
    const tagInfo = tag ? ` (${tag})` : '';
    el.textContent = `${t('step1.kitBar.ready')}${tagInfo}: ${state.kitStatus.kitDir}`;
  } else {
    el.textContent = t('step1.kitBar.autoFetch', { repo: 'galerio/WDMCH' });
  }
  renderKitManifestDetails();
}

function setKitTooltipOpen(open) {
  state.kitTooltipOpen = Boolean(open);
  const pop = $('kit-tooltip-card');
  const btn = $('btn-kit-info');
  if (pop) pop.classList.toggle('hidden', !state.kitTooltipOpen);
  if (btn) btn.setAttribute('aria-expanded', String(state.kitTooltipOpen));
}

function getSelectedDisk() {
  return state.disks.find((d) => d.id === state.selectedDiskId && d.selectable) || null;
}

function computeDryRunSignature() {
  return JSON.stringify({
    mode: state.mode,
    diskId: state.selectedDiskId,
    usbWriteMode: state.usbWriteMode,
    config: state.config,
    sshKeyContent: state.sshKeyContent,
    kitDir: state.kitStatus?.kitDir || '',
  });
}

function isDryRunVerified() {
  return Boolean(state.dryRunPassedSignature && state.dryRunPassedSignature === computeDryRunSignature());
}

function updateDryRunGateUi() {
  const flashBtn = $('btn-flash');
  const dryRunBtn = $('btn-dry-run');
  const badge = $('dryrun-gate-badge');
  if (!flashBtn || !dryRunBtn || !badge) return;

  const verified = isDryRunVerified();
  flashBtn.disabled = !verified || state.running;
  dryRunBtn.className = verified ? 'btn btn-secondary' : 'btn btn-primary';
  badge.className = verified ? 'badge badge-accent' : 'badge badge-warn';
  badge.textContent = verified ? t('step4.dryRunVerifiedBadge') : t('step4.dryRunLockedHint');
}

function setStep(nextStep) {
  if (state.running) return;
  state.step = nextStep;
  for (const panel of document.querySelectorAll('.step-panel')) {
    panel.classList.toggle('active', panel.id === `step-${nextStep}`);
  }
  for (const pill of document.querySelectorAll('.step-pill')) {
    const n = Number(pill.dataset.step);
    pill.classList.toggle('active', n === nextStep);
    pill.classList.toggle('done', n < nextStep);
    if (n === 1) pill.disabled = false;
    if (n === 2) pill.disabled = !state.mode;
    if (n === 3) pill.disabled = !state.mode || !getSelectedDisk();
    if (n === 4) pill.disabled = !state.mode || !getSelectedDisk() || !state.validation.valid;
  }
  $('btn-back').classList.toggle('hidden', nextStep === 1);
  $('btn-next').classList.toggle('hidden', nextStep === 4);
  updateNavButtons();

  if (nextStep === 2) {
    if (state.disksScannedForMode !== state.mode) {
      scanDisksOnce();
    } else {
      renderStep2();
    }
  }

  if (nextStep === 3) {
    $('preview-size-field').classList.toggle('hidden', state.mode !== 'usb');
    syncConfigToForm();
    recomputeConfigAndLayout();
  }

  if (nextStep === 4) {
    renderStep4();
  }
}

function updateNavButtons() {
  const nextBtn = $('btn-next');
  const pill4 = document.querySelector('.step-pill[data-step="4"]');
  if (pill4) {
    pill4.disabled = !state.mode || !getSelectedDisk() || !state.validation.valid || !state.layout?.ok;
  }
  if (state.step === 1) {
    nextBtn.disabled = !state.mode;
  } else if (state.step === 2) {
    const disk = getSelectedDisk();
    const blockedOnMacDirect = state.envInfo?.platform === 'darwin' && state.mode === 'direct';
    const blockedOnWinNoWsl = state.envInfo?.platform === 'win32' && state.mode === 'direct' && !state.envInfo.wslInstalled;
    nextBtn.disabled = !disk || blockedOnMacDirect || blockedOnWinNoWsl;
  } else if (state.step === 3) {
    nextBtn.disabled = !state.validation.valid || !state.layout?.ok;
  }
}

function selectMethod(mode) {
  if (state.mode !== mode) {
    state.mode = mode;
    state.selectedDiskId = null;
    state.disks = [];
    state.disksScannedForMode = null;
    state.dryRunPassedSignature = null;
  }
  $('card-method-usb').classList.toggle('selected', mode === 'usb');
  $('card-method-usb').setAttribute('aria-pressed', String(mode === 'usb'));
  $('card-method-direct').classList.toggle('selected', mode === 'direct');
  $('card-method-direct').setAttribute('aria-pressed', String(mode === 'direct'));
  updateNavButtons();
  const pill2 = document.querySelector('.step-pill[data-step="2"]');
  if (pill2) pill2.disabled = false;
}

function updateScanPillText() {
  const pill = $('scan-indicator');
  const txt = $('scan-indicator-text');
  if (!pill || !txt) return;
  if (state.scanning) {
    pill.classList.add('is-scanning');
    txt.textContent = t('step2.scanning');
    return;
  }
  pill.classList.remove('is-scanning');
  const count = state.disks.filter((d) => d.selectable).length;
  if (count === 0) txt.textContent = t('step2.scanNone');
  else if (count === 1) txt.textContent = t('step2.scanReadyOne');
  else txt.textContent = t('step2.scanReadyCount', { count });
}

async function scanDisksOnce() {
  if (!state.mode || state.scanning || state.running) return;
  state.scanning = true;
  updateScanPillText();
  try {
    state.disks = await window.wdmch.disks.scan(state.mode);
    state.disksScannedForMode = state.mode;
    const selectable = state.disks.filter((d) => d.selectable);
    if (state.selectedDiskId && !selectable.some((d) => d.id === state.selectedDiskId)) {
      state.selectedDiskId = null;
      state.dryRunPassedSignature = null;
    }
    if (!state.selectedDiskId && selectable.length === 1) {
      selectDisk(selectable[0].id);
    }
    renderStep2();
    updateNavButtons();
  } catch (err) {
    console.error('Disk scan error:', err);
  } finally {
    state.scanning = false;
    updateScanPillText();
  }
}

function selectDisk(diskId) {
  if (state.selectedDiskId !== diskId) {
    state.dryRunPassedSignature = null;
  }
  state.selectedDiskId = diskId;
  const d = getSelectedDisk();
  if (d && state.mode === 'usb') {
    state.usbWriteMode = d.usbState?.readyFat32Mbr ? 'keep' : 'format';
  }
  renderStep2();
  updateNavButtons();
}

function createBadge(text, cls) {
  const s = document.createElement('span');
  s.className = `badge ${cls}`;
  s.textContent = text;
  return s;
}

function renderStep2() {
  if (!state.mode) return;
  $('step2-heading').textContent = state.mode === 'usb' ? t('step2.headingUsb') : t('step2.headingDirect');
  $('step2-subheading').textContent = state.mode === 'usb' ? t('step2.subheadingUsb') : t('step2.subheadingDirect');

  // Platform notices
  const noticeBox = $('platform-notice-box');
  noticeBox.innerHTML = '';
  noticeBox.classList.add('hidden');

  if (state.envInfo?.platform === 'win32' && state.mode === 'direct' && !state.envInfo.wslInstalled) {
    noticeBox.classList.remove('hidden');
    const title = document.createElement('strong');
    title.textContent = t('step2.wslWarnTitle');
    const body = document.createElement('p');
    body.className = 'small';
    body.textContent = t('step2.wslWarnBody');
    const btn = document.createElement('button');
    btn.className = 'btn btn-secondary btn-sm';
    btn.type = 'button';
    btn.textContent = t('step2.switchToUsb');
    btn.addEventListener('click', () => {
      selectMethod('usb');
      scanDisksOnce();
    });
    noticeBox.append(title, body, btn);
  } else if (state.envInfo?.platform === 'darwin' && state.mode === 'direct') {
    noticeBox.classList.remove('hidden');
    const title = document.createElement('strong');
    title.textContent = t('step2.macosDirectTitle');
    const body = document.createElement('p');
    body.className = 'small';
    body.textContent = t('step2.macosDirectBody');
    const btn = document.createElement('button');
    btn.className = 'btn btn-secondary btn-sm';
    btn.type = 'button';
    btn.textContent = t('step2.switchToUsb');
    btn.addEventListener('click', () => {
      selectMethod('usb');
      scanDisksOnce();
    });
    noticeBox.append(title, body, btn);
  }

  const listEl = $('device-list');
  listEl.innerHTML = '';

  const selectable = state.disks.filter((d) => d.selectable);
  const excluded = state.disks.filter((d) => !d.selectable);

  if (selectable.length === 0) {
    const empty = document.createElement('div');
    empty.className = 'empty-state';
    empty.textContent = state.mode === 'usb' ? t('step2.emptyUsb') : t('step2.emptyDirect');
    listEl.appendChild(empty);
  } else {
    for (const d of selectable) {
      const card = document.createElement('div');
      card.className = `device-card${state.selectedDiskId === d.id ? ' selected' : ''}`;
      card.tabIndex = 0;
      card.setAttribute('role', 'button');

      const main = document.createElement('div');
      main.className = 'device-main';
      const title = document.createElement('div');
      title.className = 'device-title';
      title.textContent = `${d.model} · ${d.sizeGiB} GiB`;
      const meta = document.createElement('div');
      meta.className = 'device-meta';
      const locInfo = d.primaryDriveLetter ? `${d.primaryDriveLetter}:\\ (${d.devicePath})` : d.devicePath;
      meta.textContent = `${locInfo} · ${d.busType} · ${d.logicalSectorSize}B/sector${d.serial ? ` · S/N ${d.serial}` : ''}`;
      main.append(title, meta);

      const badges = document.createElement('div');
      badges.className = 'device-badges';
      if (state.mode === 'usb') {
        if (d.usbState?.readyFat32Mbr) {
          badges.appendChild(createBadge(t('step2.badges.usbReady'), 'badge-accent'));
        } else {
          badges.appendChild(createBadge(t('step2.badges.usbNeedsFormat'), 'badge-warn'));
        }
        if (d.usbState?.oversizedFat32Note) {
          badges.appendChild(createBadge(t('step2.badges.oversizedUsb'), 'badge-info'));
        }
      } else {
        if (d.detectedMediaType === 'ssd') badges.appendChild(createBadge(t('step2.badges.ssd'), 'badge-info'));
        else if (d.detectedMediaType === 'hdd') badges.appendChild(createBadge(t('step2.badges.hdd'), 'badge-info'));
        else badges.appendChild(createBadge(t('step2.badges.unknownMedia'), 'badge-warn'));

        badges.appendChild(createBadge(t('step2.badges.compat512'), 'badge-accent'));
        if (d.isInternalSata) {
          badges.appendChild(createBadge(t('step2.badges.internalSataCaution'), 'badge-warn'));
        }
      }

      card.append(main, badges);
      card.addEventListener('click', () => selectDisk(d.id));
      card.addEventListener('keydown', (ev) => {
        if (ev.key === 'Enter' || ev.key === ' ') {
          ev.preventDefault();
          selectDisk(d.id);
        }
      });
      listEl.appendChild(card);
    }
  }

  // USB write mode card
  const selected = getSelectedDisk();
  const usbCard = $('usb-action-card');
  if (state.mode === 'usb' && selected) {
    usbCard.classList.remove('hidden');
    const reqNote = $('usb-format-required-note');
    const radios = $('usb-action-radios');
    if (selected.usbState?.readyFat32Mbr) {
      reqNote.classList.add('hidden');
      radios.classList.remove('hidden');
      for (const r of document.querySelectorAll('input[name="usb-write-mode"]')) {
        r.checked = r.value === state.usbWriteMode;
      }
    } else {
      state.usbWriteMode = 'format';
      radios.classList.add('hidden');
      reqNote.classList.remove('hidden');
      reqNote.textContent = t('step2.usbFormatRequiredNote', {
        pt: selected.usbState?.partitionStyle || 'RAW',
        fs: selected.usbState?.fileSystem || 'NONE',
      });
    }
  } else {
    usbCard.classList.add('hidden');
  }

  // Protected disks footer accordion
  const protSummary = $('protected-disks-summary');
  const protList = $('protected-disks-list');
  protSummary.textContent = `🔒 ${t('step2.protectedTitle', { count: excluded.length })}`;
  protList.innerHTML = '';
  for (const d of excluded) {
    const row = document.createElement('div');
    row.className = 'protected-item';
    const left = document.createElement('span');
    left.textContent = `${d.model} (${d.sizeGiB} GiB · ${d.devicePath} · ${d.busType})`;
    const right = document.createElement('span');
    right.className = d.incompatible4Kn ? 'badge badge-danger' : 'badge badge-info';
    right.textContent = t(`step2.protectedReason.${d.excludedReason || 'system_disk'}`, { bus: d.busType });
    row.append(left, right);
    protList.appendChild(row);
  }
}

function syncConfigToForm() {
  const c = state.config;
  for (const r of document.querySelectorAll('input[name="cfg-distro"]')) {
    r.checked = r.value === c.DISTRO;
  }
  $('cfg-disk-type').value = c.DISK_TYPE;
  $('cfg-root-gb').value = c.ROOT_SIZE_GB;
  $('cfg-root-slider').value = Math.min(Number($('cfg-root-slider').max), Number(c.ROOT_SIZE_GB));
  $('cfg-swap-gb').value = c.SWAP_SIZE_GB;
  $('cfg-swap-slider').value = Math.min(Number($('cfg-swap-slider').max), Number(c.SWAP_SIZE_GB));
  $('cfg-data-fs').value = c.DATA_FS;
  $('cfg-data-mountpoint').value = c.DATA_MOUNTPOINT;

  const isDataNone = c.DATA_FS === 'none';
  const isDataAuto = c.DATA_SIZE_GB === 'auto';
  $('cfg-data-mountpoint').disabled = isDataNone;
  $('cfg-data-mode').disabled = isDataNone;
  $('cfg-data-gb').disabled = isDataNone;
  $('cfg-data-mode').value = isDataAuto ? 'auto' : 'manual';
  $('cfg-data-gb').classList.toggle('hidden', isDataAuto || isDataNone);
  $('cfg-data-unit').classList.toggle('hidden', isDataAuto || isDataNone);
  if (!isDataAuto) $('cfg-data-gb').value = c.DATA_SIZE_GB;

  const opGb = Number(c.OVERPROVISION_GB || 0);
  let opMode = 'auto';
  if (opGb > 0) opMode = 'gb';
  else if (c.OVERPROVISION_PCT !== 'auto') opMode = 'pct';
  $('cfg-op-mode').value = opMode;
  $('cfg-op-value').classList.toggle('hidden', opMode === 'auto');
  $('cfg-op-unit').classList.toggle('hidden', opMode === 'auto');
  if (opMode === 'pct') {
    $('cfg-op-value').min = 0;
    $('cfg-op-value').max = 80;
    $('cfg-op-value').value = Number(c.OVERPROVISION_PCT);
    $('cfg-op-unit').textContent = '%';
  } else if (opMode === 'gb') {
    $('cfg-op-value').min = 1;
    $('cfg-op-value').max = 1024;
    $('cfg-op-value').value = opGb;
    $('cfg-op-unit').textContent = 'GiB';
  }

  $('cfg-ssh-keys').value = state.sshKeyContent;
  const pwdAllowed = c.SSH_ALLOW_PASSWORD === 'yes';
  $('cfg-ssh-allow-pwd').checked = pwdAllowed;
  $('pwd-fields').classList.toggle('hidden', !pwdAllowed);
  $('cfg-root-pwd').value = c.INITIAL_ROOT_PASSWORD;
  $('cfg-root-pwd2').value = state.passwordConfirm;
  $('cfg-firewall').checked = c.ENABLE_FIREWALL === 'yes';

  $('cfg-hostname').value = c.HOSTNAME;
  $('cfg-timezone').value = c.TIMEZONE;
  $('cfg-net-mode').value = c.NET_MODE;
  $('static-net-fields').classList.toggle('hidden', c.NET_MODE !== 'static');
  $('cfg-static-ip').value = c.STATIC_IP;
  $('cfg-static-gw').value = c.STATIC_GW;
  $('cfg-static-dns').value = c.STATIC_DNS;

  $('cfg-container').value = c.CONTAINER_RUNTIME;
  $('cfg-filesharing').value = c.FILESHARING;
  $('cfg-smart').checked = c.INSTALL_SMARTMONTOOLS === 'yes';
  $('cfg-unattended').checked = c.UNATTENDED_UPGRADES === 'yes';
  $('cfg-kopia').checked = c.INSTALL_KOPIA === 'yes';
  $('cfg-wireguard').checked = c.INSTALL_WIREGUARD === 'yes';
  $('cfg-nut').checked = c.INSTALL_NUT_CLIENT === 'yes';
  $('cfg-usb-automount').checked = c.ENABLE_USB_AUTOMOUNT === 'yes';

  $('cfg-zram').checked = c.ENABLE_ZRAM === 'yes';
  $('cfg-zram-size').value = c.ZRAM_SIZE_MB;
  $('cfg-zram-algo').value = c.ZRAM_ALGO;
  updateZramAlgoNote();
  $('cfg-governor').value = c.CPU_GOVERNOR;
  $('cfg-blkdiscard').value = c.SSD_BLKDISCARD;
  $('cfg-fstrim').value = c.ENABLE_FSTRIM_TIMER;
  $('cfg-spindown').value = c.HDD_SPINDOWN_MINUTES;
  $('cfg-journald').checked = c.JOURNALD_VOLATILE === 'yes';
  $('cfg-watchdog').checked = c.ENABLE_WATCHDOG === 'yes';
}

function readFormIntoConfig() {
  const c = state.config;
  const distroEl = document.querySelector('input[name="cfg-distro"]:checked');
  if (distroEl) c.DISTRO = distroEl.value;
  c.DISK_TYPE = $('cfg-disk-type').value;

  if (state.storageManual) {
    c.ROOT_SIZE_GB = Number($('cfg-root-gb').value);
    c.SWAP_SIZE_GB = Number($('cfg-swap-gb').value);
    c.DATA_FS = $('cfg-data-fs').value;
    c.DATA_MOUNTPOINT = $('cfg-data-mountpoint').value.trim();
    c.DATA_SIZE_GB = $('cfg-data-mode').value === 'auto' ? 'auto' : Number($('cfg-data-gb').value);
    const opMode = $('cfg-op-mode').value;
    if (opMode === 'auto') {
      c.OVERPROVISION_PCT = 'auto';
      c.OVERPROVISION_GB = 0;
    } else if (opMode === 'pct') {
      c.OVERPROVISION_PCT = Number($('cfg-op-value').value);
      c.OVERPROVISION_GB = 0;
    } else {
      c.OVERPROVISION_PCT = 'auto';
      c.OVERPROVISION_GB = Math.max(1, Number($('cfg-op-value').value) || 1);
    }
  } else {
    c.ROOT_SIZE_GB = 20;
    c.SWAP_SIZE_GB = 0;
    c.DATA_FS = 'ext4';
    c.DATA_MOUNTPOINT = '/mnt/data';
    c.DATA_SIZE_GB = 'auto';
    c.OVERPROVISION_PCT = 'auto';
    c.OVERPROVISION_GB = 0;
  }

  const isDataNone = c.DATA_FS === 'none';
  const isDataAuto = c.DATA_SIZE_GB === 'auto';
  $('cfg-data-mountpoint').disabled = isDataNone;
  $('cfg-data-mode').disabled = isDataNone;
  $('cfg-data-gb').disabled = isDataNone;
  $('cfg-data-gb').classList.toggle('hidden', isDataAuto || isDataNone);
  $('cfg-data-unit').classList.toggle('hidden', isDataAuto || isDataNone);

  state.sshKeyContent = $('cfg-ssh-keys').value;
  c.SSH_ALLOW_PASSWORD = $('cfg-ssh-allow-pwd').checked ? 'yes' : 'no';
  c.INITIAL_ROOT_PASSWORD = $('cfg-root-pwd').value;
  state.passwordConfirm = $('cfg-root-pwd2').value;
  c.ENABLE_FIREWALL = $('cfg-firewall').checked ? 'yes' : 'no';

  c.HOSTNAME = $('cfg-hostname').value.trim();
  c.TIMEZONE = $('cfg-timezone').value.trim();
  c.NET_MODE = $('cfg-net-mode').value;
  c.STATIC_IP = $('cfg-static-ip').value.trim();
  c.STATIC_GW = $('cfg-static-gw').value.trim();
  c.STATIC_DNS = $('cfg-static-dns').value.trim();

  c.CONTAINER_RUNTIME = $('cfg-container').value;
  c.FILESHARING = $('cfg-filesharing').value;
  c.INSTALL_SMARTMONTOOLS = $('cfg-smart').checked ? 'yes' : 'no';
  c.UNATTENDED_UPGRADES = $('cfg-unattended').checked ? 'yes' : 'no';
  c.INSTALL_KOPIA = $('cfg-kopia').checked ? 'yes' : 'no';
  c.INSTALL_WIREGUARD = $('cfg-wireguard').checked ? 'yes' : 'no';
  c.INSTALL_NUT_CLIENT = $('cfg-nut').checked ? 'yes' : 'no';
  c.ENABLE_USB_AUTOMOUNT = $('cfg-usb-automount').checked ? 'yes' : 'no';

  c.ENABLE_ZRAM = $('cfg-zram').checked ? 'yes' : 'no';
  c.ZRAM_SIZE_MB = Number($('cfg-zram-size').value);
  c.ZRAM_ALGO = $('cfg-zram-algo').value;
  c.CPU_GOVERNOR = $('cfg-governor').value;
  c.SSD_BLKDISCARD = $('cfg-blkdiscard').value;
  c.ENABLE_FSTRIM_TIMER = $('cfg-fstrim').value;
  c.HDD_SPINDOWN_MINUTES = Number($('cfg-spindown').value);
  c.JOURNALD_VOLATILE = $('cfg-journald').checked ? 'yes' : 'no';
  c.ENABLE_WATCHDOG = $('cfg-watchdog').checked ? 'yes' : 'no';
}

async function recomputeConfigAndLayout() {
  const reqId = ++state.layoutReqSeq;
  const cfgSnapshot = { ...state.config };
  const sshSnapshot = state.sshKeyContent;
  const pwdConfirmSnapshot = state.passwordConfirm;

  const val = await window.wdmch.config.validate(cfgSnapshot, sshSnapshot);
  if (reqId !== state.layoutReqSeq) return;
  if (cfgSnapshot.SSH_ALLOW_PASSWORD === 'yes' && cfgSnapshot.INITIAL_ROOT_PASSWORD !== pwdConfirmSnapshot) {
    val.errors.push({ field: 'INITIAL_ROOT_PASSWORD', code: 'password_mismatch', params: {} });
    val.valid = false;
  }

  const selected = getSelectedDisk();
  const totalBytes =
    state.mode === 'direct' && selected
      ? selected.sizeBytes
      : state.previewSizeGiB * 1024 * 1024 * 1024;
  const detectedDiskType =
    state.mode === 'direct' && selected ? selected.detectedMediaType : cfgSnapshot.DISK_TYPE === 'hdd' ? 'hdd' : 'ssd';
  const detectedDiskSource =
    state.mode === 'direct' && selected ? selected.detectedMediaSource : 'preview';

  const layout = await window.wdmch.layout.compute({
    totalBytes,
    detectedDiskType,
    detectedDiskSource,
    config: cfgSnapshot,
  });
  if (reqId !== state.layoutReqSeq) return;

  state.validation = val;
  state.layout = layout;

  if (state.layout?.ok && state.layout.bounds) {
    $('cfg-root-slider').max = Math.min(256, state.layout.bounds.maxRootGiB);
    $('cfg-root-gb').max = state.layout.bounds.maxRootGiB;
    $('cfg-swap-slider').max = state.layout.bounds.maxSwapGiB;
    $('cfg-swap-gb').max = state.layout.bounds.maxSwapGiB;
    $('cfg-data-gb').max = state.layout.bounds.maxDataGiB;
    if ($('cfg-op-mode').value === 'gb') {
      $('cfg-op-value').max = Math.max(1, state.layout.bounds.maxDataGiB);
    }
  }

  updateZramAlgoNote();
  renderValidation();
  renderPartitionViz();
  updateNavButtons();
  updateDryRunGateUi();
}

function renderValidation() {
  const box = $('validation-banner');
  if (!box) return;
  box.innerHTML = '';

  const errors = [...(state.validation?.errors || [])];
  if (state.layout && !state.layout.ok && state.layout.error) {
    errors.push({ code: state.layout.error.code, params: state.layout.error.params || {} });
  }
  const warnings = [
    ...(state.validation?.warnings || []),
    ...(state.layout?.warnings || []),
    ...(state.layout?.notes || []),
  ];

  if (errors.length === 0 && warnings.length === 0) {
    box.classList.add('hidden');
    return;
  }
  box.classList.remove('hidden');

  if (errors.length > 0) {
    const errDiv = document.createElement('div');
    errDiv.className = 'banner banner-danger';
    const title = document.createElement('strong');
    title.textContent = t('validation.errorsTitle');
    const ul = document.createElement('ul');
    ul.className = 'small';
    for (const e of errors) {
      const li = document.createElement('li');
      li.textContent = t(`validation.${e.code}`, e.params || {});
      ul.appendChild(li);
    }
    errDiv.append(title, ul);
    box.appendChild(errDiv);
  }

  if (warnings.length > 0) {
    const warnDiv = document.createElement('div');
    warnDiv.className = 'banner banner-warn';
    const title = document.createElement('strong');
    title.textContent = t('validation.warningsTitle');
    const ul = document.createElement('ul');
    ul.className = 'small';
    for (const w of warnings) {
      const li = document.createElement('li');
      li.textContent = t(`validation.${w.code}`, w.params || {});
      ul.appendChild(li);
    }
    warnDiv.append(title, ul);
    box.appendChild(warnDiv);
  }
}

function drawPartitionBarInto(barEl, legendEl) {
  if (!barEl || !legendEl) return;
  barEl.innerHTML = '';
  legendEl.innerHTML = '';
  if (!state.layout?.ok) return;

  const labelMap = {
    firmware: t('step3.storage.barLegendFirmware'),
    root: t('step3.storage.barLegendRoot'),
    swap: t('step3.storage.barLegendSwap'),
    data: t('step3.storage.barLegendData'),
    op: t('step3.storage.barLegendOp'),
  };
  const colorMap = {
    firmware: '#64748b',
    root: '#0ea5e9',
    swap: '#8b5cf6',
    data: '#10b981',
    op: '#f59e0b',
  };

  for (const seg of state.layout.segments) {
    const div = document.createElement('div');
    div.className = `part-seg seg-${seg.id}`;
    div.style.width = `${Math.max(1.5, seg.pct)}%`;
    const sizeText = seg.gib >= 1 ? `${seg.gib.toFixed(1)} GiB` : `${seg.mib} MiB`;
    div.title = `${labelMap[seg.id]}: ${sizeText} (${seg.pct.toFixed(1)}%)`;
    if (seg.pct > 10) div.textContent = sizeText;
    barEl.appendChild(div);

    const leg = document.createElement('div');
    leg.className = 'legend-item';
    const dot = document.createElement('span');
    dot.className = 'legend-dot';
    dot.style.background = colorMap[seg.id];
    const txt = document.createElement('span');
    txt.textContent = `${labelMap[seg.id]}: ${sizeText} (${seg.pct.toFixed(1)}%)`;
    leg.append(dot, txt);
    legendEl.appendChild(leg);
  }
}

function renderPartitionViz() {
  drawPartitionBarInto($('partition-bar-step3'), $('partition-legend-step3'));
  drawPartitionBarInto($('partition-bar-step4'), $('partition-legend-step4'));
}

async function renderStep4() {
  const disk = getSelectedDisk();
  const c = state.config;
  const grid = $('summary-grid');
  grid.innerHTML = '';

  const yesNo = (v) => (v === 'yes' ? t('step4.valYes') : t('step4.valNo'));
  const tiles = [
    [t('step4.summaryMethod'), state.mode === 'usb' ? t('step1.usb.title') : t('step1.direct.title')],
    [t('step4.summaryTarget'), disk ? `${disk.model} (${disk.sizeGiB} GiB · ${disk.devicePath})` : '-'],
    [t('step4.summaryDistro'), c.DISTRO === 'debian13' ? t('step3.distro.debianTitle') : t('step3.distro.alpineTitle')],
    [
      t('step4.summaryStorage'),
      state.layout?.ok
        ? t('step4.summaryValStorage', {
            diskType: state.layout.policy.diskType.toUpperCase(),
            rootGb: c.ROOT_SIZE_GB,
            opPct: state.layout.opActualPct.toFixed(1),
          })
        : '-',
    ],
    [
      t('step4.summaryAccess'),
      t('step4.summaryValAccess', {
        ssh: state.sshKeyContent.trim() ? t('step4.valSshKey') : t('step4.valNoSshKey'),
        pwd: yesNo(c.SSH_ALLOW_PASSWORD),
        fw: yesNo(c.ENABLE_FIREWALL),
      }),
    ],
    [
      t('step4.summaryNetwork'),
      `${c.HOSTNAME} · ${c.NET_MODE === 'dhcp' ? 'DHCP' : c.STATIC_IP}`,
    ],
    [
      t('step4.summaryBundles'),
      t('step4.summaryValBundles', {
        runtime: c.CONTAINER_RUNTIME,
        smb: c.FILESHARING,
        usb: c.ENABLE_USB_AUTOMOUNT === 'yes' ? ` · ${t('step4.valUsbAutomount')}` : '',
      }),
    ],
    [
      t('step4.summaryTuning'),
      t('step4.summaryValTuning', {
        zram: c.ENABLE_ZRAM === 'yes' ? `${c.ZRAM_SIZE_MB} MiB (${c.ZRAM_ALGO})` : t('step4.valNo'),
        gov: c.CPU_GOVERNOR,
        wd: yesNo(c.ENABLE_WATCHDOG),
      }),
    ],
  ];

  for (const [lbl, val] of tiles) {
    const tile = document.createElement('div');
    tile.className = 'summary-tile';
    const l = document.createElement('div');
    l.className = 'label';
    l.textContent = lbl;
    const v = document.createElement('div');
    v.className = 'value';
    v.textContent = val;
    tile.append(l, v);
    grid.appendChild(tile);
  }

  renderPartitionViz();

  try {
    const serialized = await window.wdmch.config.serialize({
      ...c,
      INITIAL_ROOT_PASSWORD: c.INITIAL_ROOT_PASSWORD ? '********' : '',
    });
    $('preview-conf-pre').textContent = serialized;
  } catch (err) {
    $('preview-conf-pre').textContent = `# Error: ${err.message}`;
  }
  $('preview-sfdisk-pre').textContent = state.layout?.sfdiskPreview || '';

  const needsDangerFormat = state.mode === 'direct' || state.usbWriteMode === 'format' || !disk?.usbState?.readyFat32Mbr;
  $('btn-flash').textContent = needsDangerFormat ? t('step4.btnFlash') : t('step4.btnCopyStick');
  $('btn-flash').className = needsDangerFormat ? 'btn btn-danger' : 'btn btn-primary';
  updateDryRunGateUi();
}

function openDangerModal() {
  const disk = getSelectedDisk();
  if (!disk) return;
  const word = t('step4.danger.confirmWord');
  $('danger-device-box').textContent = `${t('step4.danger.deviceLabel')}: ${disk.model} — ${disk.sizeGiB} GiB — ${disk.devicePath} (${disk.busType}${disk.serial ? `, S/N ${disk.serial}` : ''})`;
  $('danger-checkbox').checked = false;
  $('danger-type-input').value = '';
  $('danger-type-label').textContent = t('step4.danger.typePrompt', { word });
  $('btn-danger-confirm').disabled = true;
  $('modal-danger').classList.remove('hidden');
}

function updateDangerConfirmBtn() {
  const word = t('step4.danger.confirmWord');
  const checked = $('danger-checkbox').checked;
  const typed = $('danger-type-input').value.trim().toUpperCase() === word.toUpperCase();
  $('btn-danger-confirm').disabled = !(checked && typed);
}

async function startExecution(action) {
  const disk = getSelectedDisk();
  if (!disk || state.running) return;
  state.running = true;
  $('btn-dry-run').disabled = true;
  $('btn-flash').disabled = true;
  $('btn-back').disabled = true;

  const execPanel = $('exec-panel');
  const cancelBtn = $('btn-exec-cancel');
  const logEl = $('exec-log');
  const fillEl = $('exec-progress-fill');
  const nextBox = $('next-steps-box');
  execPanel.classList.remove('hidden');
  if (cancelBtn) {
    cancelBtn.classList.remove('hidden');
    cancelBtn.disabled = false;
    cancelBtn.textContent = t('step4.cancelExec');
  }
  nextBox.classList.add('hidden');
  nextBox.innerHTML = '';
  logEl.textContent = '';
  fillEl.style.width = '5%';
  $('exec-status-title').textContent = t('step4.progressTitle');

  if (state.unsubLog) state.unsubLog();
  if (state.unsubProgress) state.unsubProgress();

  state.unsubLog = window.wdmch.exec.onLog((line) => {
    logEl.textContent += `${line}\n`;
    logEl.scrollTop = logEl.scrollHeight;
  });
  state.unsubProgress = window.wdmch.exec.onProgress((p) => {
    if (typeof p.percent === 'number') {
      fillEl.style.width = `${p.percent}%`;
    }
  });

  try {
    await window.wdmch.exec.run({
      mode: state.mode,
      action,
      targetId: disk.id,
      formatUsb: state.usbWriteMode === 'format',
      config: state.config,
      sshKeyContent: state.sshKeyContent,
    });
    fillEl.style.width = '100%';
    $('exec-status-title').textContent = action === 'dry-run' ? t('step4.dryRunSuccessTitle') : t('step4.successTitle');
    state.kitStatus = await window.wdmch.kit.status();
    renderKitBar();
    updateZramAlgoNote();
    if (action === 'dry-run') {
      state.dryRunPassedSignature = computeDryRunSignature();
    } else if (action === 'flash') {
      const steps = getArrayTranslation(state.mode === 'usb' ? 'step4.nextStepsUsb' : 'step4.nextStepsDirect');
      const ol = document.createElement('ol');
      for (const s of steps) {
        const li = document.createElement('li');
        li.textContent = s;
        ol.appendChild(li);
      }
      nextBox.appendChild(ol);
      nextBox.classList.remove('hidden');
    }
  } catch (err) {
    if (action === 'dry-run') {
      state.dryRunPassedSignature = null;
    }
    logEl.textContent += `\nERROR: ${err.message}\n`;
    logEl.scrollTop = logEl.scrollHeight;
  } finally {
    state.running = false;
    $('btn-dry-run').disabled = false;
    $('btn-back').disabled = false;
    if (cancelBtn) {
      cancelBtn.classList.add('hidden');
      cancelBtn.disabled = false;
      cancelBtn.textContent = t('step4.cancelExec');
    }
    updateDryRunGateUi();
  }
}

function renderCreditsModal() {
  const activeMeta = state.locales.find((l) => l.code === state.localeCode);
  $('credits-translators-heading').textContent = t('credits.translatorsHeading', {
    lang: activeMeta?.nativeName || state.localeCode,
  });
  $('credits-translators-list').textContent = activeMeta?.authors?.join(', ') || 'galerio';

  const ul = $('credits-community-list');
  ul.innerHTML = '';
  for (const item of state.appInfo?.credits || []) {
    const li = document.createElement('li');
    const a = document.createElement('a');
    a.href = '#';
    a.className = 'link-inline';
    a.textContent = item.name;
    a.addEventListener('click', (e) => {
      e.preventDefault();
      window.wdmch.openExternal(item.url);
    });
    li.append(a, document.createTextNode(` — ${item.detail}`));
    ul.appendChild(li);
  }
}

function renderTranslationsModal() {
  const tbody = $('locale-table-body');
  tbody.innerHTML = '';
  for (const loc of state.locales) {
    const tr = document.createElement('tr');
    const tdName = document.createElement('td');
    tdName.textContent = `${loc.nativeName} (${loc.name})`;
    const tdCode = document.createElement('td');
    tdCode.textContent = loc.code;
    const tdPct = document.createElement('td');
    tdPct.textContent = `${loc.completenessPct}%`;
    const tdAuthors = document.createElement('td');
    tdAuthors.textContent = loc.authors.join(', ') || '-';
    const tdSource = document.createElement('td');
    tdSource.textContent = loc.isCustom ? t('translations.sourceCustom') : t('translations.sourceBuiltIn');
    tr.append(tdName, tdCode, tdPct, tdAuthors, tdSource);
    tbody.appendChild(tr);
  }
}

function bindEvents() {
  $('lang-select').addEventListener('change', async (e) => {
    await loadLocale(e.target.value);
  });

  $('btn-theme').addEventListener('click', () => {
    state.theme = state.theme === 'dark' ? 'light' : 'dark';
    document.documentElement.setAttribute('data-theme', state.theme);
    updateThemeButton();
  });

  $('btn-credits').addEventListener('click', () => {
    renderCreditsModal();
    $('modal-credits').classList.remove('hidden');
  });
  $('btn-credits-close').addEventListener('click', () => $('modal-credits').classList.add('hidden'));
  $('btn-credits-close-x').addEventListener('click', () => $('modal-credits').classList.add('hidden'));
  $('btn-open-author').addEventListener('click', () => window.wdmch.openExternal(state.appInfo.authorUrl));
  $('btn-open-repo').addEventListener('click', () => window.wdmch.openExternal(state.appInfo.repoUrl));

  $('link-author').addEventListener('click', (e) => {
    e.preventDefault();
    window.wdmch.openExternal(state.appInfo.authorUrl);
  });
  $('link-repo').addEventListener('click', (e) => {
    e.preventDefault();
    window.wdmch.openExternal(state.appInfo.repoUrl);
  });

  $('btn-translations').addEventListener('click', () => {
    $('trans-feedback').classList.add('hidden');
    renderTranslationsModal();
    $('modal-translations').classList.remove('hidden');
  });
  $('btn-trans-close').addEventListener('click', () => $('modal-translations').classList.add('hidden'));
  $('btn-trans-close-x').addEventListener('click', () => $('modal-translations').classList.add('hidden'));

  $('btn-export-locale').addEventListener('click', async () => {
    const res = await window.wdmch.i18n.exportTemplate();
    if (!res.canceled) {
      $('trans-feedback').textContent = t('translations.exportedMsg', { path: res.filePath });
      $('trans-feedback').classList.remove('hidden');
    }
  });
  $('btn-open-locales-dir').addEventListener('click', () => window.wdmch.i18n.openUserDir());
  $('btn-reload-locales').addEventListener('click', async () => {
    await window.wdmch.i18n.reload();
    await refreshLocaleList(state.localeCode);
    renderTranslationsModal();
    $('trans-feedback').textContent = t('translations.reloadedMsg', { count: state.locales.length });
    $('trans-feedback').classList.remove('hidden');
  });

  // Stepper navigation
  for (const pill of document.querySelectorAll('.step-pill')) {
    pill.addEventListener('click', () => {
      if (!pill.disabled) setStep(Number(pill.dataset.step));
    });
  }
  $('btn-back').addEventListener('click', () => setStep(Math.max(1, state.step - 1)));
  $('btn-next').addEventListener('click', () => setStep(Math.min(4, state.step + 1)));

  // Step 1
  const bindCardActivate = (el, mode) => {
    el.addEventListener('click', () => selectMethod(mode));
    el.addEventListener('keydown', (ev) => {
      if (ev.key === 'Enter' || ev.key === ' ') {
        ev.preventDefault();
        selectMethod(mode);
      }
    });
  };
  bindCardActivate($('card-method-usb'), 'usb');
  bindCardActivate($('card-method-direct'), 'direct');

  $('btn-kit-info').addEventListener('click', (e) => {
    e.stopPropagation();
    setKitTooltipOpen(!state.kitTooltipOpen);
  });
  $('btn-kit-info').addEventListener('mouseenter', () => setKitTooltipOpen(true));
  $('btn-kit-info').parentElement.addEventListener('mouseleave', () => setKitTooltipOpen(false));
  document.addEventListener('click', (e) => {
    if (state.kitTooltipOpen && !$('btn-kit-info').parentElement.contains(e.target)) {
      setKitTooltipOpen(false);
    }
  });
  document.addEventListener('keydown', (e) => {
    if (e.key === 'Escape' && state.kitTooltipOpen) {
      setKitTooltipOpen(false);
    }
  });

  $('btn-browse-kit').addEventListener('click', async () => {
    $('kit-error-text').classList.add('hidden');
    const res = await window.wdmch.kit.browseDir();
    if (!res.canceled && res.status) {
      if (res.status.ready) {
        state.kitStatus = res.status;
        state.dryRunPassedSignature = null;
        renderKitBar();
        updateZramAlgoNote();
        if (state.step >= 3 && state.config) recomputeConfigAndLayout();
        updateDryRunGateUi();
      } else {
        $('kit-error-text').textContent = t('step1.kitBar.invalidFolder', {
          file: res.status.missingFile || 'SHA256SUMS',
        });
        $('kit-error-text').classList.remove('hidden');
      }
    }
  });

  $('btn-reset-kit').addEventListener('click', async () => {
    $('kit-error-text').classList.add('hidden');
    state.kitStatus = await window.wdmch.kit.resetCustom();
    state.dryRunPassedSignature = null;
    renderKitBar();
    updateZramAlgoNote();
    if (state.step >= 3 && state.config) recomputeConfigAndLayout();
    updateDryRunGateUi();
  });

  // Step 2
  $('btn-refresh-disks').addEventListener('click', scanDisksOnce);
  for (const r of document.querySelectorAll('input[name="usb-write-mode"]')) {
    r.addEventListener('change', (e) => {
      state.usbWriteMode = e.target.value;
      state.dryRunPassedSignature = null;
      updateDryRunGateUi();
    });
  }

  // Step 3
  $('btn-storage-auto').addEventListener('click', () => {
    state.storageManual = false;
    $('btn-storage-auto').classList.add('active');
    $('btn-storage-manual').classList.remove('active');
    $('storage-manual-fields').classList.add('hidden');
    readFormIntoConfig();
    syncConfigToForm();
    recomputeConfigAndLayout();
  });
  $('btn-storage-manual').addEventListener('click', () => {
    state.storageManual = true;
    $('btn-storage-manual').classList.add('active');
    $('btn-storage-auto').classList.remove('active');
    $('storage-manual-fields').classList.remove('hidden');
    recomputeConfigAndLayout();
  });

  $('cfg-preview-size').addEventListener('change', (e) => {
    state.previewSizeGiB = Number(e.target.value);
    recomputeConfigAndLayout();
  });
  $('cfg-root-slider').addEventListener('input', (e) => {
    $('cfg-root-gb').value = e.target.value;
    readFormIntoConfig();
    recomputeConfigAndLayout();
  });
  $('cfg-root-gb').addEventListener('input', (e) => {
    $('cfg-root-slider').value = e.target.value;
    readFormIntoConfig();
    recomputeConfigAndLayout();
  });
  $('cfg-swap-slider').addEventListener('input', (e) => {
    $('cfg-swap-gb').value = e.target.value;
    readFormIntoConfig();
    recomputeConfigAndLayout();
  });
  $('cfg-swap-gb').addEventListener('input', (e) => {
    $('cfg-swap-slider').value = e.target.value;
    readFormIntoConfig();
    recomputeConfigAndLayout();
  });
  $('cfg-data-mode').addEventListener('change', () => {
    const showManual = $('cfg-data-mode').value === 'manual' && $('cfg-data-fs').value !== 'none';
    $('cfg-data-gb').classList.toggle('hidden', !showManual);
    $('cfg-data-unit').classList.toggle('hidden', !showManual);
    readFormIntoConfig();
    recomputeConfigAndLayout();
  });
  $('cfg-op-mode').addEventListener('change', () => {
    const opMode = $('cfg-op-mode').value;
    const isAuto = opMode === 'auto';
    $('cfg-op-value').classList.toggle('hidden', isAuto);
    $('cfg-op-unit').classList.toggle('hidden', isAuto);
    if (opMode === 'pct') {
      $('cfg-op-value').min = 0;
      $('cfg-op-value').max = 80;
      $('cfg-op-value').value = state.config.OVERPROVISION_PCT === 'auto' ? 15 : Number(state.config.OVERPROVISION_PCT);
      $('cfg-op-unit').textContent = '%';
    } else if (opMode === 'gb') {
      $('cfg-op-value').min = 1;
      $('cfg-op-value').max = state.layout?.bounds?.maxDataGiB || 1024;
      $('cfg-op-value').value = Number(state.config.OVERPROVISION_GB) > 0 ? Number(state.config.OVERPROVISION_GB) : 16;
      $('cfg-op-unit').textContent = 'GiB';
    }
    readFormIntoConfig();
    recomputeConfigAndLayout();
  });
  $('cfg-ssh-allow-pwd').addEventListener('change', () => {
    $('pwd-fields').classList.toggle('hidden', !$('cfg-ssh-allow-pwd').checked);
    readFormIntoConfig();
    recomputeConfigAndLayout();
  });
  $('cfg-net-mode').addEventListener('change', () => {
    $('static-net-fields').classList.toggle('hidden', $('cfg-net-mode').value !== 'static');
    readFormIntoConfig();
    recomputeConfigAndLayout();
  });

  const formIds = [
    'cfg-disk-type', 'cfg-data-fs', 'cfg-data-mountpoint', 'cfg-data-gb',
    'cfg-op-value', 'cfg-ssh-keys', 'cfg-root-pwd', 'cfg-root-pwd2',
    'cfg-firewall', 'cfg-hostname', 'cfg-timezone', 'cfg-static-ip',
    'cfg-static-gw', 'cfg-static-dns', 'cfg-container', 'cfg-filesharing',
    'cfg-smart', 'cfg-unattended', 'cfg-kopia', 'cfg-wireguard', 'cfg-nut', 'cfg-usb-automount',
    'cfg-zram', 'cfg-zram-size', 'cfg-zram-algo', 'cfg-governor',
    'cfg-blkdiscard', 'cfg-fstrim', 'cfg-spindown', 'cfg-journald', 'cfg-watchdog',
  ];
  for (const id of formIds) {
    const el = $(id);
    const evt = el.tagName.toLowerCase() === 'select' || el.type === 'checkbox' ? 'change' : 'input';
    el.addEventListener(evt, () => {
      readFormIntoConfig();
      recomputeConfigAndLayout();
    });
  }
  for (const r of document.querySelectorAll('input[name="cfg-distro"]')) {
    r.addEventListener('change', () => {
      readFormIntoConfig();
      recomputeConfigAndLayout();
    });
  }

  $('btn-browse-ssh').addEventListener('click', async () => {
    const res = await window.wdmch.ssh.browseKeyFile();
    if (!res.canceled && res.content) {
      state.sshKeyContent = res.content;
      $('cfg-ssh-keys').value = res.content;
      recomputeConfigAndLayout();
    }
  });

  $('ssh-detected-select').addEventListener('change', (e) => {
    const opt = e.target.selectedOptions[0];
    if (opt?.dataset?.content) {
      state.sshKeyContent = opt.dataset.content;
      $('cfg-ssh-keys').value = opt.dataset.content;
      recomputeConfigAndLayout();
    }
  });

  $('btn-reset-defaults').addEventListener('click', async () => {
    state.config = await window.wdmch.config.getDefaults();
    state.config.TIMEZONE = state.appInfo?.defaultTimezone || 'UTC';
    state.passwordConfirm = '';
    state.storageManual = false;
    state.dryRunPassedSignature = null;
    $('btn-storage-auto').classList.add('active');
    $('btn-storage-manual').classList.remove('active');
    $('storage-manual-fields').classList.add('hidden');
    syncConfigToForm();
    recomputeConfigAndLayout();
  });

  $('btn-import-conf').addEventListener('click', async () => {
    try {
      const res = await window.wdmch.config.importFile();
      if (!res.canceled && res.config) {
        state.config = res.config;
        state.passwordConfirm = res.config.INITIAL_ROOT_PASSWORD || '';
        state.storageManual = true;
        state.dryRunPassedSignature = null;
        $('btn-storage-manual').classList.add('active');
        $('btn-storage-auto').classList.remove('active');
        $('storage-manual-fields').classList.remove('hidden');
        syncConfigToForm();
        recomputeConfigAndLayout();
      }
    } catch (err) {
      alert(err.message);
    }
  });

  $('btn-export-conf').addEventListener('click', async () => {
    try {
      await window.wdmch.config.exportFile(state.config);
    } catch (err) {
      alert(err.message);
    }
  });

  // Step 4 & Danger modal
  $('btn-dry-run').addEventListener('click', () => startExecution('dry-run'));
  $('btn-flash').addEventListener('click', () => {
    const disk = getSelectedDisk();
    const needsDangerFormat =
      state.mode === 'direct' || state.usbWriteMode === 'format' || !disk?.usbState?.readyFat32Mbr;
    if (needsDangerFormat) {
      openDangerModal();
    } else {
      startExecution('flash');
    }
  });
  $('danger-checkbox').addEventListener('change', updateDangerConfirmBtn);
  $('danger-type-input').addEventListener('input', updateDangerConfirmBtn);
  $('btn-danger-cancel').addEventListener('click', () => $('modal-danger').classList.add('hidden'));
  $('btn-danger-confirm').addEventListener('click', () => {
    $('modal-danger').classList.add('hidden');
    startExecution('flash');
  });

  $('btn-exec-cancel').addEventListener('click', async () => {
    if (!state.running) return;
    $('btn-exec-cancel').disabled = true;
    $('btn-exec-cancel').textContent = t('step4.cancelingExec');
    await window.wdmch.exec.cancel();
  });

  $('btn-copy-log').addEventListener('click', async () => {
    await navigator.clipboard.writeText($('exec-log').textContent || '');
    const orig = t('step4.copyLog');
    $('btn-copy-log').textContent = t('step4.copiedLog');
    setTimeout(() => {
      $('btn-copy-log').textContent = orig;
    }, 1400);
  });
}

async function init() {
  const [appInfo, kitStatus, defaultConfig, localKeys] = await Promise.all([
    window.wdmch.getAppInfo(),
    window.wdmch.kit.status(),
    window.wdmch.config.getDefaults(),
    window.wdmch.ssh.detectLocalKeys(),
  ]);
  state.appInfo = appInfo;
  state.kitStatus = kitStatus;
  state.config = defaultConfig;
  if (state.appInfo?.defaultTimezone) {
    state.config.TIMEZONE = state.appInfo.defaultTimezone;
  }

  if (localKeys.length > 0) {
    const sel = $('ssh-detected-select');
    sel.classList.remove('hidden');
    for (const k of localKeys) {
      const opt = document.createElement('option');
      opt.value = k.name;
      opt.textContent = k.name;
      opt.dataset.content = k.content;
      sel.appendChild(opt);
    }
    state.sshKeyContent = localKeys[0].content;
  }

  bindEvents();
  await refreshLocaleList();
  renderKitBar();
  setStep(1);

  window.wdmch.env.check().then((envInfo) => {
    state.envInfo = envInfo;
    if (state.step === 2) {
      renderStep2();
      updateNavButtons();
    }
  }).catch(() => {});
}

init().catch((err) => {
  console.error('Failed to initialize WDMCH Installer UI:', err);
});
