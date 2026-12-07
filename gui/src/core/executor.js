'use strict';

const fs = require('node:fs');
const os = require('node:os');
const path = require('node:path');
const { spawn } = require('node:child_process');

const { validateConfig, serializeConfig, sanitizeSshKeysText } = require('./config-engine');
const { computeLayout, emitSfdisk } = require('./disk-layout');
const { detectDisks, assertSafeTarget } = require('./disk-detector');
const { ensureKit } = require('./kit-manager');

function quotePsSingle(str) {
  return `'${String(str).replace(/'/g, "''")}'`;
}

function quoteAppleScriptShell(str) {
  return String(str).replace(/\\/g, '\\\\').replace(/"/g, '\\"');
}

function runSpawnStream(cmd, args, { env = process.env, onLog, signal } = {}) {
  return new Promise((resolve, reject) => {
    const child = spawn(cmd, args, {
      shell: false,
      windowsHide: true,
      env,
    });

    const onChunk = (buf) => {
      const text = buf.toString('utf8');
      for (const line of text.split(/\r?\n/)) {
        if (line !== '') onLog(line);
      }
    };

    child.stdout.on('data', onChunk);
    child.stderr.on('data', onChunk);
    child.on('error', reject);
    child.on('close', (code) => {
      if (code === 0) resolve({ code: 0 });
      else {
        const err = new Error(`${path.basename(cmd)} exited with code ${code}`);
        err.exitCode = code;
        reject(err);
      }
    });

    if (signal) {
      const onAbort = () => {
        try {
          child.kill('SIGTERM');
        } catch {
          // Ignore kill failures
        }
      };
      signal.addEventListener('abort', onAbort, { once: true });
      child.on('close', () => signal.removeEventListener('abort', onAbort));
    }
  });
}

function stageCoreRootForLinuxElevation(coreRoot, jobDir) {
  const insideFuseAppImage =
    Boolean(process.env.APPIMAGE) ||
    coreRoot.startsWith('/tmp/.mount_') ||
    coreRoot.includes('/.mount_');
  if (!insideFuseAppImage) {
    return coreRoot;
  }

  const stagedRoot = path.join(jobDir, 'wdmch-core');
  fs.mkdirSync(stagedRoot, { recursive: true });

  for (const rel of ['builder', path.join('installer', 'lib'), path.join('installer', 'wdmch-update.sh'), 'config']) {
    const src = path.join(coreRoot, rel);
    if (fs.existsSync(src)) {
      const dst = path.join(stagedRoot, rel);
      fs.mkdirSync(path.dirname(dst), { recursive: true });
      fs.cpSync(src, dst, { recursive: true });
    }
  }
  return stagedRoot;
}

async function runWindowsElevatedPowerShell({ scriptPath, psParams, onLog, signal, jobDir }) {
  const logFile = path.join(jobDir, 'elevated.log');
  const exitFile = path.join(jobDir, 'elevated.exit');
  const runnerPs1 = path.join(jobDir, 'run-elevated.ps1');

  const paramPairs = Object.entries(psParams)
    .filter(([, v]) => v !== undefined && v !== null && v !== false)
    .map(([k, v]) => {
      if (v === true) return `-${k}`;
      return `-${k} ${quotePsSingle(v)}`;
    })
    .join(' ');

  const wrapperBody = [
    '$ErrorActionPreference = "Continue"',
    `$logPath = ${quotePsSingle(logFile)}`,
    `$exitPath = ${quotePsSingle(exitFile)}`,
    '$utf8NoBom = New-Object System.Text.UTF8Encoding($false)',
    'function Write-Utf8Log([string]$line) {',
    '  [System.IO.File]::AppendAllText($logPath, $line + "`n", $utf8NoBom)',
    '}',
    '$code = 0',
    '$global:LASTEXITCODE = 0',
    'try {',
    `  & ${quotePsSingle(scriptPath)} ${paramPairs} *>&1 | ForEach-Object { Write-Utf8Log ($_.ToString()) }`,
    '  if ($null -ne $LASTEXITCODE -and $LASTEXITCODE -ne 0) { $code = $LASTEXITCODE }',
    '} catch {',
    '  Write-Utf8Log ($_ | Out-String)',
    '  $code = 1',
    '} finally {',
    '  [System.IO.File]::WriteAllText($exitPath, "$code", $utf8NoBom)',
    '}',
    '',
  ].join('\r\n');

  fs.writeFileSync(runnerPs1, `\uFEFF${wrapperBody}`, 'utf8');

  let readOffset = 0;
  let partial = '';
  const flushLog = () => {
    if (!fs.existsSync(logFile)) return;
    const buf = fs.readFileSync(logFile);
    if (buf.length <= readOffset) return;
    const chunk = buf.subarray(readOffset).toString('utf8');
    readOffset = buf.length;
    const combined = partial + chunk;
    const parts = combined.split(/\r?\n/);
    partial = parts.pop() || '';
    for (const line of parts) {
      if (line.trim() !== '') onLog(line);
    }
  };

  const pollTimer = setInterval(flushLog, 350);
  try {
    const argList = `-NoProfile -ExecutionPolicy Bypass -File "${runnerPs1}"`;
    const launchCmd = `Start-Process -FilePath 'powershell.exe' -ArgumentList ${quotePsSingle(argList)} -Verb RunAs -Wait -WindowStyle Hidden`;
    await runSpawnStream('powershell.exe', ['-NoProfile', '-NonInteractive', '-Command', launchCmd], {
      onLog,
      signal,
    });
    flushLog();
    if (partial.trim()) onLog(partial.trim());
    const exitCode = fs.existsSync(exitFile) ? Number(fs.readFileSync(exitFile, 'utf8').trim()) : 1;
    if (exitCode !== 0) {
      throw new Error(`Elevated PowerShell operation failed with exit code ${exitCode}`);
    }
  } finally {
    clearInterval(pollTimer);
  }
}

async function runMacosElevatedScript({ scriptPath, cliArgs, onLog, signal, jobDir }) {
  const logFile = path.join(jobDir, 'macos-elevated.log');
  const exitFile = path.join(jobDir, 'macos-elevated.exit');
  const shellCmd = [scriptPath, ...cliArgs]
    .map((a) => `'${String(a).replace(/'/g, "'\\''")}'`)
    .join(' ');
  const fullCmd = `${shellCmd} > '${logFile.replace(/'/g, "'\\''")}' 2>&1; echo $? > '${exitFile.replace(/'/g, "'\\''")}'`;

  let readOffset = 0;
  const flushLog = () => {
    if (!fs.existsSync(logFile)) return;
    const buf = fs.readFileSync(logFile);
    if (buf.length <= readOffset) return;
    const chunk = buf.subarray(readOffset).toString('utf8');
    readOffset = buf.length;
    for (const line of chunk.split(/\r?\n/)) {
      if (line.trim()) onLog(line);
    }
  };
  const pollTimer = setInterval(flushLog, 350);
  try {
    await runSpawnStream(
      'osascript',
      ['-e', `do shell script "${quoteAppleScriptShell(fullCmd)}" with administrator privileges`],
      { onLog, signal }
    );
    flushLog();
    const exitCode = fs.existsSync(exitFile) ? Number(fs.readFileSync(exitFile, 'utf8').trim()) : 1;
    if (exitCode !== 0) {
      throw new Error(`Administrator script failed with exit code ${exitCode}`);
    }
  } finally {
    clearInterval(pollTimer);
  }
}

async function runOperation({
  coreRoot,
  kitDir,
  cacheBuildDir,
  mode,
  action,
  targetId,
  formatUsb = false,
  config,
  sshKeyContent = '',
  envInfo,
  onLog = () => {},
  onProgress = () => {},
  signal = null,
}) {
  const hasSshKey = sshKeyContent.trim().length > 0;
  const validation = validateConfig(config, { hasSshKey, sshKeyContent });
  if (!validation.valid) {
    const err = new Error('Configuration validation failed');
    err.code = 'invalid_config';
    err.validation = validation;
    throw err;
  }

  onProgress({ stage: 'verify_target', percent: 5 });
  const freshDisks = await detectDisks(mode);
  const target = assertSafeTarget(freshDisks, targetId, mode);
  onLog(`[safety] Verified target: ${target.model} (${target.devicePath}, ${target.sizeGiB} GiB, ${target.busType})`);

  // macOS direct dry-run can be simulated cleanly without WSL2/Linux
  if (process.platform === 'darwin' && mode === 'direct' && action === 'dry-run') {
    const layout = computeLayout({
      totalBytes: target.sizeBytes,
      detectedDiskType: target.detectedMediaType,
      detectedDiskSource: target.detectedMediaSource,
      config,
    });
    if (!layout.ok) {
      throw new Error(`Layout computation failed: ${layout.error?.code || 'unknown'}`);
    }
    onLog('[dry-run] macOS simulation of GPT layout & Over-Provisioning:');
    onLog(emitSfdisk(layout));
    onProgress({ stage: 'done', percent: 100 });
    return { ok: true, dryRun: true, target };
  }

  if (process.platform === 'darwin' && mode === 'direct' && action === 'flash') {
    const err = new Error('Direct ext4/SATA flashing is not supported natively on macOS. Use USB Installer mode on macOS, or flash directly from Linux or Windows+WSL2.');
    err.code = 'macos_direct_unsupported';
    throw err;
  }

  onProgress({ stage: 'kit', percent: 10 });
  await ensureKit({
    destDir: kitDir,
    onProgress: (p) => {
      const mapped = p.percent !== null ? Math.round(10 + p.percent * 0.35) : null;
      onProgress({ stage: 'kit', detail: p.stage, percent: mapped });
    },
    signal,
  });

  const jobDir = fs.mkdtempSync(path.join(os.tmpdir(), 'wdmch-job-'));
  try {
    try {
      fs.chmodSync(jobDir, 0o700);
    } catch {
      // Ignore on Windows
    }

    const confPath = path.join(jobDir, 'wdmch-install.conf');
    fs.writeFileSync(confPath, serializeConfig(config), { encoding: 'utf8', mode: 0o600 });

    let sshPath = '';
    if (hasSshKey) {
      sshPath = path.join(jobDir, 'authorized_keys');
      fs.writeFileSync(sshPath, sanitizeSshKeysText(sshKeyContent), { encoding: 'utf8', mode: 0o600 });
    }

    onProgress({ stage: 'execute', percent: 50 });

    if (mode === 'usb') {
      if (action === 'dry-run') {
        onLog(`[dry-run] USB target: ${target.model} (${target.devicePath}, ${target.sizeGiB} GiB)`);
        onLog(`[dry-run] USB format needed: ${formatUsb || !target.usbState?.readyFat32Mbr ? 'YES (MBR + FAT32)' : 'NO (keep existing FAT32)'}`);
        onLog(`[dry-run] Kit verified at: ${kitDir}`);
        onLog(`[dry-run] Config validated (distro=${config.DISTRO}, disk=${config.DISK_TYPE}, root=${config.ROOT_SIZE_GB}G, data=${config.DATA_FS}, net=${config.NET_MODE})`);
        onProgress({ stage: 'done', percent: 100 });
        return { ok: true, dryRun: true, target };
      }

      if (process.platform === 'win32') {
        const scriptPath = path.join(coreRoot, 'builder', 'prepare-usb.ps1');
        const needsFormat = formatUsb || !target.usbState?.readyFat32Mbr;
        const psParams = {
          TreePath: kitDir,
          ConfigPath: confPath,
          SshPubKey: sshPath || undefined,
          NoAutoFetch: true,
        };
        if (needsFormat) {
          psParams.DiskNumber = String(target.diskNumber);
          psParams.Format = true;
          psParams.Yes = true;
        } else {
          psParams.DriveLetter = target.primaryDriveLetter;
        }

        if (needsFormat && !envInfo?.isAdmin) {
          onLog('[usb] Requesting Administrator permission (UAC) to format USB stick as MBR + FAT32...');
          await runWindowsElevatedPowerShell({ scriptPath, psParams, onLog, signal, jobDir });
        } else {
          const cliArgs = ['-NoProfile', '-ExecutionPolicy', 'Bypass', '-File', scriptPath];
          for (const [k, v] of Object.entries(psParams)) {
            if (v === undefined || v === null || v === false) continue;
            cliArgs.push(`-${k}`);
            if (v !== true) cliArgs.push(String(v));
          }
          await runSpawnStream('powershell.exe', cliArgs, { onLog, signal });
        }
      } else if (process.platform === 'linux') {
        const needsFormat = formatUsb || !target.usbState?.readyFat32Mbr;
        const effectiveCoreRoot =
          needsFormat && !envInfo?.isAdmin ? stageCoreRootForLinuxElevation(coreRoot, jobDir) : coreRoot;
        const scriptPath = path.join(effectiveCoreRoot, 'builder', 'prepare-usb.sh');
        const args = [scriptPath, '--tree', kitDir, '--config', confPath, '--no-auto-fetch'];
        if (sshPath) args.push('--ssh-keys', sshPath);
        if (needsFormat) {
          args.push('--device', target.devicePath, '--yes');
          const cmd = envInfo?.isAdmin ? 'bash' : 'pkexec';
          const cmdArgs = envInfo?.isAdmin ? args : ['bash', ...args];
          await runSpawnStream(cmd, cmdArgs, { onLog, signal });
        } else {
          args.push('--mount', target.usbState.mountPoint);
          await runSpawnStream('bash', args, { onLog, signal });
        }
      } else if (process.platform === 'darwin') {
        const scriptPath = path.join(coreRoot, 'builder', 'prepare-usb-macos.sh');
        const needsFormat = formatUsb || !target.usbState?.readyFat32Mbr;
        const args = ['--tree', kitDir, '--config', confPath, '--no-auto-fetch'];
        if (sshPath) args.push('--ssh-keys', sshPath);
        if (needsFormat) {
          args.push('--device', target.devicePath, '--yes');
          if (envInfo?.isAdmin) {
            await runSpawnStream('bash', [scriptPath, ...args], { onLog, signal });
          } else {
            onLog('[usb] Requesting macOS Administrator permission to format USB stick...');
            await runMacosElevatedScript({ scriptPath, cliArgs: args, onLog, signal, jobDir });
          }
        } else {
          args.push('--mount', target.usbState.mountPoint);
          await runSpawnStream('bash', [scriptPath, ...args], { onLog, signal });
        }
      }
    } else {
      // Direct disk flash mode
      const diskTypeArg = config.DISK_TYPE !== 'auto' ? config.DISK_TYPE : '';
      if (process.platform === 'win32') {
        const scriptPath = path.join(coreRoot, 'builder', 'flash-disk-direct.ps1');
        const psParams = {
          DiskNumber: String(target.diskNumber),
          ConfigPath: confPath,
          TreePath: kitDir,
          SshPubKey: sshPath || undefined,
          DiskType: diskTypeArg || undefined,
          NoAutoFetch: true,
          DryRun: action === 'dry-run',
          Yes: action === 'flash',
        };
        if (!envInfo?.isAdmin) {
          onLog('[direct] Requesting Administrator permission (UAC) for WSL2 raw disk passthrough...');
          await runWindowsElevatedPowerShell({ scriptPath, psParams, onLog, signal, jobDir });
        } else {
          const cliArgs = ['-NoProfile', '-ExecutionPolicy', 'Bypass', '-File', scriptPath];
          for (const [k, v] of Object.entries(psParams)) {
            if (v === undefined || v === null || v === false) continue;
            cliArgs.push(`-${k}`);
            if (v !== true) cliArgs.push(String(v));
          }
          await runSpawnStream('powershell.exe', cliArgs, { onLog, signal });
        }
      } else if (process.platform === 'linux') {
        const effectiveCoreRoot = !envInfo?.isAdmin ? stageCoreRootForLinuxElevation(coreRoot, jobDir) : coreRoot;
        const scriptPath = path.join(effectiveCoreRoot, 'builder', 'flash-disk-direct.sh');
        const args = [
          scriptPath,
          '--device',
          target.devicePath,
          '--config',
          confPath,
          '--tree',
          kitDir,
          '--no-auto-fetch',
        ];
        if (sshPath) args.push('--ssh-keys', sshPath);
        if (diskTypeArg) args.push('--disk-type', diskTypeArg);
        args.push(action === 'dry-run' ? '--dry-run' : '--yes');

        const childEnv = { ...process.env, WDMCH_BUILD_DIR: cacheBuildDir };
        if (action === 'dry-run' && !envInfo?.isAdmin) {
          // Reading block device size in dry-run or full flash may still need root on Linux
          await runSpawnStream('pkexec', ['env', `WDMCH_BUILD_DIR=${cacheBuildDir}`, 'bash', ...args], {
            env: childEnv,
            onLog,
            signal,
          });
        } else if (envInfo?.isAdmin) {
          await runSpawnStream('bash', args, { env: childEnv, onLog, signal });
        } else {
          await runSpawnStream('pkexec', ['env', `WDMCH_BUILD_DIR=${cacheBuildDir}`, 'bash', ...args], {
            env: childEnv,
            onLog,
            signal,
          });
        }
      }
    }

    onProgress({ stage: 'done', percent: 100 });
    return { ok: true, dryRun: action === 'dry-run', target };
  } finally {
    fs.rmSync(jobDir, { recursive: true, force: true });
  }
}

module.exports = {
  runOperation,
  quotePsSingle,
};
