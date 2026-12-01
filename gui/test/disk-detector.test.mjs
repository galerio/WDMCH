import test from 'node:test';
import assert from 'node:assert/strict';
import { createRequire } from 'node:module';

const require = createRequire(import.meta.url);
const detector = require('../src/core/disk-detector.js');

const GIB = 1024 ** 3;

test('Windows probe blocks OS NVMe, RAID, empty card readers, and 4Kn while allowing 512e SSD/HDD', () => {
  const fixture = {
    systemDriveLetter: 'C',
    pagefileLetters: ['C'],
    disks: [
      { Number: 0, FriendlyName: 'Samsung SSD 9100 PRO 2TB', Size: 2000 * GIB, BusType: 'NVMe', LogicalSectorSize: 512, PartitionStyle: 'GPT', OperationalStatus: 'Online', IsBoot: true, IsSystem: true },
      { Number: 1, FriendlyName: 'Intel Raid 1 Volume', Size: 1000 * GIB, BusType: 'RAID', LogicalSectorSize: 512, PartitionStyle: 'GPT', OperationalStatus: 'Online', IsBoot: false, IsSystem: false },
      { Number: 2, FriendlyName: 'Generic USB SD Reader', Size: 0, BusType: 'USB', LogicalSectorSize: 0, PartitionStyle: 'RAW', OperationalStatus: 'No Media', IsBoot: false, IsSystem: false },
      { Number: 3, FriendlyName: 'Crucial BX500 USB-SATA', Size: 120 * GIB, BusType: 'USB', LogicalSectorSize: 512, PartitionStyle: 'GPT', OperationalStatus: 'Online', IsBoot: false, IsSystem: false },
      { Number: 4, FriendlyName: 'Enterprise 4Kn HDD', Size: 4000 * GIB, BusType: 'USB', LogicalSectorSize: 4096, PartitionStyle: 'GPT', OperationalStatus: 'Online', IsBoot: false, IsSystem: false },
    ],
    physicalDisks: [
      { DeviceId: '3', MediaType: 'SSD' },
      { DeviceId: '4', MediaType: 'HDD' },
    ],
    partitions: [
      { DiskNumber: 0, PartitionNumber: 3, DriveLetter: 'C', GptType: '{ebd0a0a2-b9e5-4433-87c0-68b6b72699c7}' },
      { DiskNumber: 1, PartitionNumber: 1, DriveLetter: 'D' },
    ],
    volumes: [],
  };

  const disks = detector.parseWindowsProbeOutput(fixture, 'direct');
  // Empty SD reader (size 0) is filtered out
  assert.equal(disks.length, 4);

  const nvme = disks.find((d) => d.diskNumber === 0);
  assert.equal(nvme.isSystemDisk, true);
  assert.equal(nvme.selectable, false);
  assert.throws(() => detector.assertSafeTarget(disks, nvme.id, 'direct'), /system disk/i);

  const raid = disks.find((d) => d.diskNumber === 1);
  assert.equal(raid.selectable, false);
  assert.equal(raid.excludedReason, 'unsupported_bus');

  const ssd = disks.find((d) => d.diskNumber === 3);
  assert.equal(ssd.selectable, true);
  assert.equal(ssd.detectedMediaType, 'ssd');
  assert.equal(detector.assertSafeTarget(disks, ssd.id, 'direct').diskNumber, 3);

  const fourKn = disks.find((d) => d.diskNumber === 4);
  assert.equal(fourKn.selectable, false);
  assert.equal(fourKn.incompatible4Kn, true);
  assert.throws(() => detector.assertSafeTarget(disks, fourKn.id, 'direct'), /4Kn/);
});

test('Windows USB probe distinguishes ready MBR+FAT32 stick from exFAT/GPT stick', () => {
  const fixture = {
    systemDriveLetter: 'C',
    pagefileLetters: [],
    disks: [
      { Number: 5, FriendlyName: 'SanDisk Ultra 16GB', Size: 16 * GIB, BusType: 'USB', LogicalSectorSize: 512, PartitionStyle: 'MBR', OperationalStatus: 'Online', IsBoot: false, IsSystem: false },
      { Number: 6, FriendlyName: 'Kingston 64GB', Size: 64 * GIB, BusType: 'USB', LogicalSectorSize: 512, PartitionStyle: 'GPT', OperationalStatus: 'Online', IsBoot: false, IsSystem: false },
    ],
    physicalDisks: [],
    partitions: [
      { DiskNumber: 5, PartitionNumber: 1, DriveLetter: 'E' },
      { DiskNumber: 6, PartitionNumber: 1, DriveLetter: 'F' },
    ],
    volumes: [
      { DriveLetter: 'E', FileSystem: 'FAT32', DriveType: 'Removable' },
      { DriveLetter: 'F', FileSystem: 'exFAT', DriveType: 'Removable' },
    ],
  };

  const disks = detector.parseWindowsProbeOutput(fixture, 'usb');
  const d5 = disks.find((d) => d.diskNumber === 5);
  const d6 = disks.find((d) => d.diskNumber === 6);
  assert.equal(d5.selectable, true);
  assert.equal(d5.usbState.readyFat32Mbr, true);
  assert.equal(d6.selectable, true);
  assert.equal(d6.usbState.readyFat32Mbr, false);
  assert.equal(d6.usbState.oversizedFat32Note, true);
});

test('Linux lsblk probe protects LVM/crypt root disk and detects USB/SATA targets', () => {
  const lsblkFixture = {
    blockdevices: [
      {
        name: 'sda',
        path: '/dev/sda',
        size: 500 * GIB,
        type: 'disk',
        tran: 'sata',
        rm: false,
        rota: false,
        model: 'OS_SSD',
        'log-sec': 512,
        children: [
          {
            name: 'sda1',
            type: 'part',
            mountpoints: ['/boot/efi'],
          },
          {
            name: 'sda2',
            type: 'part',
            children: [{ name: 'vg0-root', type: 'lvm', mountpoints: ['/'] }],
          },
        ],
      },
      {
        name: 'sdb',
        path: '/dev/sdb',
        size: 4000 * GIB,
        type: 'disk',
        tran: 'usb',
        rm: false,
        rota: true,
        model: 'WD_Red_4TB',
        'log-sec': 512,
        children: [],
      },
    ],
  };

  const disks = detector.parseLinuxProbeOutput(lsblkFixture, 'direct');
  const osDisk = disks.find((d) => d.devicePath === '/dev/sda');
  const targetHdd = disks.find((d) => d.devicePath === '/dev/sdb');
  assert.equal(osDisk.isSystemDisk, true);
  assert.equal(osDisk.selectable, false);
  assert.equal(targetHdd.selectable, true);
  assert.equal(targetHdd.detectedMediaType, 'hdd');
});

test('macOS plist parser protects internal APFS root disk and detects external FAT32 USB', () => {
  const listPlist = `<?xml version="1.0" encoding="UTF-8"?>
<plist version="1.0"><dict>
  <key>WholeDisks</key><array><string>disk0</string><string>disk2</string></array>
  <key>AllDisksAndPartitions</key><array>
    <dict><key>DeviceIdentifier</key><string>disk2</string><key>Content</key><string>FDisk_partition_scheme</string>
      <key>Partitions</key><array><dict><key>Content</key><string>DOS_FAT_32</string><key>MountPoint</key><string>/Volumes/WDMCH_USB</string></dict></array>
    </dict>
  </array>
</dict></plist>`;

  const rootInfoPlist = `<plist version="1.0"><dict><key>ParentWholeDisk</key><string>disk3</string></dict></plist>`;
  const disk0Plist = `<plist version="1.0"><dict><key>Internal</key><true/><key>DeviceLocation</key><string>Internal</string><key>TotalSize</key><integer>${512 * GIB}</integer><key>BusProtocol</key><string>NVMe</string></dict></plist>`;
  const disk2Plist = `<plist version="1.0"><dict><key>Internal</key><false/><key>DeviceLocation</key><string>External</string><key>BusProtocol</key><string>USB</string><key>RemovableMedia</key><true/><key>MediaName</key><string>SanDisk Cruzer</string><key>TotalSize</key><integer>${16 * GIB}</integer><key>DeviceBlockSize</key><integer>512</integer></dict></plist>`;

  const disks = detector.parseMacosDisks(
    {
      listPlist,
      rootInfoPlist,
      apfsPhysicalStores: ['disk0s2'],
      infoByDiskId: { disk0: disk0Plist, disk2: disk2Plist },
    },
    'usb'
  );

  const d0 = disks.find((d) => d.devicePath === '/dev/disk0');
  const d2 = disks.find((d) => d.devicePath === '/dev/disk2');
  assert.equal(d0.isSystemDisk, true);
  assert.equal(d0.selectable, false);
  assert.equal(d2.selectable, true);
  assert.equal(d2.usbState.readyFat32Mbr, true);
  assert.equal(d2.usbState.mountPoint, '/Volumes/WDMCH_USB');
});
