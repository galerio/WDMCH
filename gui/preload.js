'use strict';

const { contextBridge, ipcRenderer } = require('electron');

contextBridge.exposeInMainWorld('wdmch', {
  getAppInfo: () => ipcRenderer.invoke('app:getInfo'),

  i18n: {
    list: () => ipcRenderer.invoke('i18n:list'),
    getBundle: (code) => ipcRenderer.invoke('i18n:getBundle', code),
    reload: () => ipcRenderer.invoke('i18n:reload'),
    openUserDir: () => ipcRenderer.invoke('i18n:openUserDir'),
    exportTemplate: () => ipcRenderer.invoke('i18n:exportTemplate'),
  },

  env: {
    check: () => ipcRenderer.invoke('env:check'),
  },

  disks: {
    scan: (mode) => ipcRenderer.invoke('disks:scan', mode),
  },

  layout: {
    compute: (payload) => ipcRenderer.invoke('layout:compute', payload),
  },

  config: {
    getDefaults: () => ipcRenderer.invoke('config:getDefaults'),
    validate: (config, sshKeyContent) => ipcRenderer.invoke('config:validate', { config, sshKeyContent }),
    serialize: (config) => ipcRenderer.invoke('config:serialize', config),
    importFile: () => ipcRenderer.invoke('config:importFile'),
    exportFile: (config) => ipcRenderer.invoke('config:exportFile', config),
  },

  ssh: {
    detectLocalKeys: () => ipcRenderer.invoke('ssh:detectLocalKeys'),
    browseKeyFile: () => ipcRenderer.invoke('ssh:browseKeyFile'),
  },

  kit: {
    status: () => ipcRenderer.invoke('kit:status'),
    browseDir: () => ipcRenderer.invoke('kit:browseDir'),
    resetCustom: () => ipcRenderer.invoke('kit:resetCustom'),
  },

  exec: {
    run: (payload) => ipcRenderer.invoke('exec:run', payload),
    cancel: () => ipcRenderer.invoke('exec:cancel'),
    onLog: (cb) => {
      const handler = (_ev, line) => cb(line);
      ipcRenderer.on('exec:log', handler);
      return () => ipcRenderer.removeListener('exec:log', handler);
    },
    onProgress: (cb) => {
      const handler = (_ev, prog) => cb(prog);
      ipcRenderer.on('exec:progress', handler);
      return () => ipcRenderer.removeListener('exec:progress', handler);
    },
  },

  openExternal: (url) => ipcRenderer.invoke('shell:openExternal', url),
});
