'use strict';

const fs = require('node:fs');
const os = require('node:os');
const path = require('node:path');
const { app, BrowserWindow, ipcMain, dialog, shell } = require('electron');

const configEngine = require('./src/core/config-engine');
const diskLayout = require('./src/core/disk-layout');
const diskDetector = require('./src/core/disk-detector');
const { I18nManager } = require('./src/core/i18n');
const kitManager = require('./src/core/kit-manager');
const executor = require('./src/core/executor');

const REPO_URL = 'https://github.com/galerio/WDMCH';
const AUTHOR_URL = 'https://github.com/galerio';
const ALLOWED_EXTERNAL_HOSTS = new Set(['github.com', 'www.debian.org', 'alpinelinux.org']);
const MAX_IMPORT_FILE_BYTES = 1024 * 1024;

function readSmallUtf8File(filePath, maxBytes = MAX_IMPORT_FILE_BYTES) {
  const stat = fs.statSync(filePath);
  if (!stat.isFile()) {
    throw new Error('Selected path is not a regular file');
  }
  if (stat.size > maxBytes) {
    throw new Error(`Selected file is too large (${stat.size} bytes; max ${maxBytes} bytes)`);
  }
  return fs.readFileSync(filePath, 'utf8');
}

const COMMUNITY_CREDITS = [
  {
    name: 'symops / symo',
    url: 'https://github.com/symops',
    detail: 'symops/monarch-6.18 (Linux 6.18 LTS kernel) & symops/verona-tool',
  },
  {
    name: 'Fireblossom',
    url: 'https://github.com/Fireblossom',
    detail: 'Fireblossom/wd-mch-kernel (4.9 -> 6.18 RTD1295 porting groundwork)',
  },
  {
    name: 'qzydustin',
    url: 'https://github.com/qzydustin',
    detail: 'Hardware testing, G2227 PMIC DVFS, 0 W power-off, USB VBUS, BPF_JIT',
  },
  {
    name: 'dominicusin',
    url: 'https://github.com/dominicusin',
    detail: 'dominicusin/alpine-wdmch-builder (CI validation & safety guard inspiration)',
  },
  {
    name: 'sgissi',
    url: 'https://github.com/sgissi',
    detail: 'sgissi/wdmch-tools (fwtablectl firmware table documentation)',
  },
  {
    name: 'Alex-N (Lötzimmer) & 4PDA Community',
    url: 'https://github.com/galerio/WDMCH/blob/main/CREDITS.md',
    detail: 'Early RTD1295 Android reverse-engineering, GPT slots & serial recovery',
  },
  {
    name: 'Andreas Färber & Linux Kernel Contributors',
    url: 'https://github.com/galerio/WDMCH/blob/main/CREDITS.md',
    detail: 'Mainline Realtek RTD1295 / RTD129x SoC support',
  },
];

let mainWindow = null;
let i18nManager = null;
let activeAbortController = null;
let customKitDir = null;

function getPaths() {
  const coreRoot = app.isPackaged
    ? path.join(process.resourcesPath, 'wdmch-core')
    : path.resolve(__dirname, '..');
  const userData = app.getPath('userData');
  const userLocalesDir = path.join(userData, 'locales');
  const defaultKitDir = app.isPackaged
    ? path.join(userData, 'kit-cache', 'usb-tree')
    : path.join(coreRoot, 'dist', 'usb-tree');
  const cacheBuildDir = path.join(userData, 'build-cache');
  return {
    coreRoot,
    userData,
    userLocalesDir,
    kitDir: customKitDir || defaultKitDir,
    cacheBuildDir,
    bundledLocalesDir: path.join(__dirname, 'locales'),
  };
}

function createWindow() {
  const isSmoke = process.env.WDMCH_SMOKE_TEST === '1';
  mainWindow = new BrowserWindow({
    width: 1140,
    height: 780,
    minWidth: 960,
    minHeight: 660,
    show: false,
    backgroundColor: '#0f141b',
    autoHideMenuBar: true,
    icon: path.join(__dirname, 'assets', 'icon.png'),
    webPreferences: {
      preload: path.join(__dirname, 'preload.js'),
      contextIsolation: true,
      nodeIntegration: false,
      sandbox: true,
    },
  });

  const consoleErrors = [];
  mainWindow.webContents.on('console-message', (_event, level, message) => {
    if (level >= 3) consoleErrors.push(message);
  });

  mainWindow.once('ready-to-show', () => {
    if (!isSmoke) {
      mainWindow.show();
    }
  });

  mainWindow.loadFile(path.join(__dirname, 'src', 'renderer', 'index.html'));

  if (isSmoke) {
    mainWindow.webContents.once('did-finish-load', async () => {
      try {
        await new Promise((r) => setTimeout(r, 400));
        const res = await mainWindow.webContents.executeJavaScript(`(async () => {
          const langSelect = document.getElementById('lang-select');
          for (let i = 0; i < 40 && (!langSelect || langSelect.options.length < 2); i++) {
            await new Promise(r => setTimeout(r, 100));
          }
          const title = document.title;
          const footerText = document.querySelector('footer')?.textContent || '';
          const step1Heading = document.querySelector('[data-i18n="step1.heading"]')?.textContent || '';
          const locales = Array.from(langSelect?.options || []).map(o => o.value);
          langSelect.value = 'it';
          langSelect.dispatchEvent(new Event('change'));
          await new Promise(r => setTimeout(r, 150));
          const itHeading = document.querySelector('[data-i18n="step1.heading"]')?.textContent || '';
          const kitOptionalText = document.getElementById('kit-optional-badge')?.textContent || '';
          const mainRect = document.querySelector('.main-content').getBoundingClientRect();
          const viewportWidth = window.innerWidth;

          // Navigate to Step 3 manually in DOM to measure manual storage layout bounds
          document.getElementById('card-method-usb').click();
          document.getElementById('step-1').classList.remove('active');
          document.getElementById('step-3').classList.add('active');
          document.getElementById('btn-storage-manual').click();
          await new Promise(r => setTimeout(r, 100));
          const dataModeRect = document.getElementById('cfg-data-mode').getBoundingClientRect();
          const opModeRect = document.getElementById('cfg-op-mode').getBoundingClientRect();

          // Check Step 4 flash button starts locked before Dry-Run
          const flashDisabledBeforeDryRun = document.getElementById('btn-flash').disabled;

          return {
            title,
            footerText,
            step1Heading,
            itHeading,
            kitOptionalText,
            locales,
            mainWidth: mainRect.width,
            viewportWidth,
            dataRight: dataModeRect.right,
            opLeft: opModeRect.left,
            flashDisabledBeforeDryRun,
          };
        })()`);
        if (consoleErrors.length > 0) {
          throw new Error(`Console errors detected: ${consoleErrors.join('; ')}`);
        }
        if (!res.footerText.includes('galerio')) {
          throw new Error('Footer is missing author credit galerio');
        }
        if (!res.locales.includes('en') || !res.locales.includes('it')) {
          throw new Error(`Expected en and it locales, got ${JSON.stringify(res.locales)}`);
        }
        if (!res.itHeading.includes('Scegli come installare Linux')) {
          throw new Error(`Italian switch did not update heading: ${res.itHeading}`);
        }
        if (!res.kitOptionalText.includes('Opzionale')) {
          throw new Error(`Kit optional badge missing expected Italian text: ${res.kitOptionalText}`);
        }
        if (Math.abs(res.mainWidth - res.viewportWidth) > 2) {
          throw new Error(`Main scrollbar container width (${res.mainWidth}) does not match viewport width (${res.viewportWidth})`);
        }
        if (res.dataRight > res.opLeft - 4) {
          throw new Error(`Dropdown overlap detected: dataRight=${res.dataRight}, opLeft=${res.opLeft}`);
        }
        if (!res.flashDisabledBeforeDryRun) {
          throw new Error('Step 4 flash button must be disabled before Dry-Run verification');
        }
        console.log('SMOKE_TEST_OK', JSON.stringify(res));
        app.exit(0);
      } catch (err) {
        console.error('SMOKE_TEST_FAILED:', err);
        app.exit(1);
      }
    });
  }
}

function setupIpc() {
  const paths = getPaths();
  fs.mkdirSync(paths.userLocalesDir, { recursive: true });
  i18nManager = new I18nManager({
    bundledDir: paths.bundledLocalesDir,
    userDir: paths.userLocalesDir,
  });

  ipcMain.handle('app:getInfo', () => ({
    name: 'WDMCH Installer',
    version: app.getVersion(),
    platform: process.platform,
    arch: process.arch,
    isPackaged: app.isPackaged,
    author: 'galerio',
    authorUrl: AUTHOR_URL,
    repoUrl: REPO_URL,
    translationsDocUrl: `${REPO_URL}/blob/main/docs/TRANSLATIONS.md`,
    credits: COMMUNITY_CREDITS,
    systemLocale: app.getLocale(),
    defaultTimezone: Intl.DateTimeFormat().resolvedOptions().timeZone || 'UTC',
  }));

  ipcMain.handle('i18n:list', () => ({
    locales: i18nManager.getAvailableLocales(),
    initialCode: i18nManager.resolveInitialLocale(app.getLocale()),
    userLocalesDir: getPaths().userLocalesDir,
  }));

  ipcMain.handle('i18n:getBundle', (_ev, code) => ({
    code,
    bundle: i18nManager.getMergedBundle(code),
    meta: i18nManager.getAvailableLocales().find((l) => l.code === code) || null,
  }));

  ipcMain.handle('i18n:reload', () => {
    i18nManager.reload();
    return i18nManager.getAvailableLocales();
  });

  ipcMain.handle('i18n:openUserDir', async () => {
    const dir = getPaths().userLocalesDir;
    fs.mkdirSync(dir, { recursive: true });
    await shell.openPath(dir);
    return dir;
  });

  ipcMain.handle('i18n:exportTemplate', async () => {
    const { canceled, filePath } = await dialog.showSaveDialog(mainWindow, {
      title: 'Export English Translation Template',
      defaultPath: path.join(getPaths().userLocalesDir, 'en-template.json'),
      filters: [{ name: 'JSON Locale', extensions: ['json'] }],
    });
    if (canceled || !filePath) return { canceled: true };
    i18nManager.exportEnglishTemplate(filePath);
    return { canceled: false, filePath };
  });

  ipcMain.handle('env:check', () => diskDetector.checkEnvironment());

  ipcMain.handle('disks:scan', (_ev, mode) => diskDetector.detectDisks(mode || 'direct'));

  ipcMain.handle('layout:compute', (_ev, payload) => {
    const res = diskLayout.computeLayout(payload || {});
    if (!res.ok) {
      return { ok: false, error: res.error, policy: res.policy };
    }
    return {
      ...res,
      totalSectors: res.totalSectors.toString(),
      usableEnd: res.usableEnd.toString(),
      allocatedEnd: res.allocatedEnd.toString(),
      opRequestedSectors: res.opRequestedSectors.toString(),
      opActualSectors: res.opActualSectors.toString(),
      rootPart: {
        ...res.rootPart,
        start: res.rootPart.start.toString(),
        size: res.rootPart.size.toString(),
      },
      swapPart: res.swapPart
        ? { ...res.swapPart, start: res.swapPart.start.toString(), size: res.swapPart.size.toString() }
        : null,
      dataPart: res.dataPart
        ? { ...res.dataPart, start: res.dataPart.start.toString(), size: res.dataPart.size.toString() }
        : null,
      partitions: res.partitions.map((p) => ({
        ...p,
        start: p.start.toString(),
        size: p.size.toString(),
      })),
      segments: res.segments.map((s) => ({
        ...s,
        sectors: s.sectors.toString(),
      })),
      sfdiskPreview: diskLayout.emitSfdisk(res),
    };
  });

  ipcMain.handle('config:getDefaults', () => configEngine.getDefaultConfig());
  ipcMain.handle('config:validate', (_ev, { config, sshKeyContent }) => {
    const kitStatus = kitManager.inspectKit(getPaths().kitDir);
    return configEngine.validateConfig(config, {
      hasSshKey: Boolean(sshKeyContent && sshKeyContent.trim()),
      sshKeyContent: sshKeyContent || '',
      supportedZramAlgos: kitStatus.ready ? kitStatus.kitMeta?.zramAlgorithms : undefined,
      veronaStatic: kitStatus.ready ? kitStatus.kitMeta?.veronaStatic : undefined,
    });
  });
  ipcMain.handle('config:serialize', (_ev, config) => configEngine.serializeConfig(config));

  ipcMain.handle('config:importFile', async () => {
    const { canceled, filePaths } = await dialog.showOpenDialog(mainWindow, {
      title: 'Import wdmch-install.conf',
      properties: ['openFile'],
      filters: [{ name: 'WDMCH Config', extensions: ['conf', 'example', 'txt'] }, { name: 'All Files', extensions: ['*'] }],
    });
    if (canceled || !filePaths?.[0]) return { canceled: true };
    const text = readSmallUtf8File(filePaths[0]);
    const config = configEngine.parseConfigText(text);
    return { canceled: false, filePath: filePaths[0], config };
  });

  ipcMain.handle('config:exportFile', async (_ev, config) => {
    const { canceled, filePath } = await dialog.showSaveDialog(mainWindow, {
      title: 'Export wdmch-install.conf',
      defaultPath: 'wdmch-install.conf',
      filters: [{ name: 'WDMCH Config', extensions: ['conf'] }],
    });
    if (canceled || !filePath) return { canceled: true };
    fs.writeFileSync(filePath, configEngine.serializeConfig(config), 'utf8');
    return { canceled: false, filePath };
  });

  ipcMain.handle('ssh:detectLocalKeys', () => {
    const sshDir = path.join(os.homedir(), '.ssh');
    const candidates = ['id_ed25519.pub', 'id_ecdsa.pub', 'id_rsa.pub'];
    const found = [];
    for (const name of candidates) {
      const fp = path.join(sshDir, name);
      if (fs.existsSync(fp)) {
        try {
          const content = fs.readFileSync(fp, 'utf8').trim();
          if (configEngine.hasValidSshPublicKey(content)) {
            found.push({ name, path: fp, content });
          }
        } catch {
          // Ignore unreadable key file
        }
      }
    }
    return found;
  });

  ipcMain.handle('ssh:browseKeyFile', async () => {
    const { canceled, filePaths } = await dialog.showOpenDialog(mainWindow, {
      title: 'Select SSH Public Key',
      defaultPath: path.join(os.homedir(), '.ssh'),
      properties: ['openFile'],
      filters: [{ name: 'Public Key', extensions: ['pub', 'txt'] }, { name: 'All Files', extensions: ['*'] }],
    });
    if (canceled || !filePaths?.[0]) return { canceled: true };
    const content = readSmallUtf8File(filePaths[0]).trim();
    return { canceled: false, filePath: filePaths[0], content };
  });

  ipcMain.handle('kit:status', () => ({
    ...kitManager.inspectKit(getPaths().kitDir),
    isCustom: Boolean(customKitDir),
  }));

  ipcMain.handle('kit:browseDir', async () => {
    const { canceled, filePaths } = await dialog.showOpenDialog(mainWindow, {
      title: 'Select Extracted usb-tree Directory',
      properties: ['openDirectory'],
    });
    if (canceled || !filePaths?.[0]) return { canceled: true };
    const status = kitManager.inspectKit(filePaths[0]);
    if (status.ready) {
      customKitDir = filePaths[0];
    }
    return {
      canceled: false,
      status: { ...status, isCustom: Boolean(customKitDir) },
    };
  });

  ipcMain.handle('kit:resetCustom', () => {
    customKitDir = null;
    return {
      ...kitManager.inspectKit(getPaths().kitDir),
      isCustom: false,
    };
  });

  ipcMain.handle('exec:run', async (_ev, payload) => {
    if (activeAbortController) {
      throw new Error('Another operation is already running');
    }
    activeAbortController = new AbortController();
    const { coreRoot, kitDir, cacheBuildDir } = getPaths();
    try {
      const envInfo = await diskDetector.checkEnvironment();
      return await executor.runOperation({
        coreRoot,
        kitDir,
        cacheBuildDir,
        mode: payload.mode,
        action: payload.action,
        targetId: payload.targetId,
        formatUsb: Boolean(payload.formatUsb),
        config: payload.config,
        sshKeyContent: payload.sshKeyContent || '',
        envInfo,
        signal: activeAbortController.signal,
        onLog: (line) => {
          if (mainWindow && !mainWindow.isDestroyed()) {
            mainWindow.webContents.send('exec:log', line);
          }
        },
        onProgress: (prog) => {
          if (mainWindow && !mainWindow.isDestroyed()) {
            mainWindow.webContents.send('exec:progress', prog);
          }
        },
      });
    } finally {
      activeAbortController = null;
    }
  });

  ipcMain.handle('exec:cancel', () => {
    if (activeAbortController) {
      activeAbortController.abort();
      return true;
    }
    return false;
  });

  ipcMain.handle('shell:openExternal', async (_ev, rawUrl) => {
    const u = new URL(String(rawUrl));
    if (u.protocol !== 'https:' || !ALLOWED_EXTERNAL_HOSTS.has(u.hostname)) {
      throw new Error(`Blocked external URL: ${rawUrl}`);
    }
    await shell.openExternal(u.toString());
    return true;
  });
}

app.whenReady().then(() => {
  setupIpc();
  createWindow();
  app.on('activate', () => {
    if (BrowserWindow.getAllWindows().length === 0) createWindow();
  });
});

app.on('window-all-closed', () => {
  if (process.platform !== 'darwin') app.quit();
});
