#!/usr/bin/env python3
import json
import os
import sys
import tempfile
import unittest
from pathlib import Path
from unittest import mock

ROOT = Path(__file__).resolve().parent.parent
sys.path.insert(0, str(ROOT / "helpers"))
import drive_helper as dh  # noqa: E402


SAMPLE_LSBLK = json.dumps({
    "blockdevices": [
        {
            "name": "nvme0n1", "kname": "nvme0n1", "path": "/dev/nvme0n1", "type": "disk",
            "tran": "nvme", "rm": False, "hotplug": False, "model": "Samsung 990 PRO", "size": 2000000000000,
            "children": [
                {
                    "name": "nvme0n1p2", "kname": "nvme0n1p2", "path": "/dev/nvme0n1p2", "type": "part",
                    "label": "root", "fstype": "btrfs", "size": 1900000000000,
                    "mountpoint": "/", "fsused": 500000000000, "fssize": 1900000000000, "ro": False,
                }
            ],
        },
        {
            "name": "sdb", "kname": "sdb", "path": "/dev/sdb", "type": "disk",
            "tran": "usb", "rm": True, "hotplug": True, "model": "SanDisk Extreme", "size": 1000000000000,
            "children": [
                {
                    "name": "sdb1", "kname": "sdb1", "path": "/dev/sdb1", "type": "part",
                    "label": "BACKUP", "fstype": "exfat", "size": 1000000000000,
                    "mountpoint": "/run/media/yann/BACKUP", "fsused": 400000000000, "fssize": 1000000000000, "ro": False,
                }
            ],
        },
        {
            "name": "sdc", "kname": "sdc", "path": "/dev/sdc", "type": "disk",
            "tran": "usb", "rm": True, "hotplug": True, "model": "USB Root", "size": 64000000000,
            "children": [
                {
                    "name": "sdc1", "kname": "sdc1", "path": "/dev/sdc1", "type": "part",
                    "label": "BOOTUSB", "fstype": "ext4", "size": 64000000000,
                    "mountpoint": "/home", "fsused": 1000000000, "fssize": 64000000000, "ro": False,
                }
            ],
        },
    ]
})


class DriveHelperTests(unittest.TestCase):
    def test_safe_dev_path_validation(self):
        self.assertTrue(dh.is_safe_dev_path("/dev/sdb"))
        self.assertTrue(dh.is_safe_dev_path("/dev/sdb1"))
        self.assertTrue(dh.is_safe_dev_path("/dev/nvme0n1p2"))
        self.assertTrue(dh.is_safe_dev_path("/dev/mmcblk0p1"))
        self.assertFalse(dh.is_safe_dev_path("/dev/sda;id"))
        self.assertFalse(dh.is_safe_dev_path("/dev/loop0"))
        self.assertFalse(dh.is_safe_dev_path("/tmp/fake"))

    def test_parse_lsblk_and_sysfs_temp_and_protected_filtering(self):
        with tempfile.TemporaryDirectory() as fake_sys:
            hw = os.path.join(fake_sys, "class", "nvme", "nvme0", "hwmon1")
            os.makedirs(hw)
            Path(hw, "temp1_input").write_text("43500\n", encoding="utf-8")

            rem, intl = dh.parse_lsblk_devices(SAMPLE_LSBLK, sys_root=fake_sys)
            # Only sdb is eligible removable (sdc mounts /home -> protected -> forced to internal!)
            self.assertEqual([d["path"] for d in rem], ["/dev/sdb"])
            self.assertEqual(rem[0]["partitions"][0]["usedPct"], 40)
            nvme = [d for d in intl if d["kname"] == "nvme0n1"][0]
            self.assertEqual(nvme["tempC"], 44)

            ds = dh.parse_diskstats(" 259 0 nvme0n1 10 0 2048 5 20 0 4096 8 0 0 0\n")
            self.assertEqual(ds["nvme0n1"], (2048 * 512, 4096 * 512))

    def test_read_sysfs_usb_speed_and_usb3_fallback_detection(self):
        with tempfile.TemporaryDirectory() as fake_sys:
            # USB 3.2 drive running at full 10 Gbps
            usb_fast = os.path.join(fake_sys, "devices", "pci0", "usb2", "2-1")
            blk_fast = os.path.join(usb_fast, "2-1:1.0", "host0", "target0", "block", "sdb")
            os.makedirs(blk_fast)
            Path(usb_fast, "speed").write_text("10000\n", encoding="utf-8")
            Path(usb_fast, "version").write_text(" 3.20\n", encoding="utf-8")
            os.makedirs(os.path.join(fake_sys, "block"), exist_ok=True)
            os.symlink(blk_fast, os.path.join(fake_sys, "block", "sdb"))

            info_fast = dh._read_sysfs_usb_info("sdb", sys_root=fake_sys)
            self.assertEqual(info_fast["usbSpeedMbps"], 10000)
            self.assertEqual(info_fast["usbVersion"], "3.20")
            self.assertFalse(info_fast["usbSlow"])

            # USB 3.2 drive negotiated down to USB 2.0 (480 Mbps) -> usbSlow=True!
            usb_slow = os.path.join(fake_sys, "devices", "pci0", "usb1", "1-2")
            blk_slow = os.path.join(usb_slow, "1-2:1.0", "host1", "target1", "block", "sdd")
            os.makedirs(blk_slow)
            Path(usb_slow, "speed").write_text("480\n", encoding="utf-8")
            Path(usb_slow, "version").write_text(" 3.20\n", encoding="utf-8")
            os.symlink(blk_slow, os.path.join(fake_sys, "block", "sdd"))

            info_slow = dh._read_sysfs_usb_info("sdd", sys_root=fake_sys)
            self.assertEqual(info_slow["usbSpeedMbps"], 480)
            self.assertTrue(info_slow["usbSlow"])

            # Pure USB 2.0 stick at 480 Mbps -> NOT slow!
            usb2 = os.path.join(fake_sys, "devices", "pci0", "usb1", "1-3")
            blk_usb2 = os.path.join(usb2, "1-3:1.0", "block", "sde")
            os.makedirs(blk_usb2)
            Path(usb2, "speed").write_text("480\n", encoding="utf-8")
            Path(usb2, "version").write_text(" 2.00\n", encoding="utf-8")
            os.symlink(blk_usb2, os.path.join(fake_sys, "block", "sde"))

            info_usb2 = dh._read_sysfs_usb_info("sde", sys_root=fake_sys)
            self.assertEqual(info_usb2["usbSpeedMbps"], 480)
            self.assertFalse(info_usb2["usbSlow"])

            # Symlink escaping sys_root MUST be rejected safely
            outside = tempfile.mkdtemp()
            try:
                Path(outside, "speed").write_text("480\n", encoding="utf-8")
                os.symlink(outside, os.path.join(fake_sys, "block", "sdf"))
                self.assertEqual(dh._read_sysfs_usb_info("sdf", sys_root=fake_sys)["usbSpeedMbps"], 0)
            finally:
                Path(outside, "speed").unlink(missing_ok=True)
                os.rmdir(outside)

    def test_parse_network_mounts(self):
        sample = "\n".join([
            "25 1 0:23 / / rw,relatime - btrfs /dev/nvme0n1p2 rw",
            "88 25 0:49 / /mnt/nas/media rw,relatime - smb3 //truenas.local/Media rw",
            "89 25 0:50 / /mnt/nas/my\\040docs rw,relatime - nfs4 10.0.0.5:/export/docs rw",
            "90 25 0:51 / /mnt/pve rw,relatime - fuse.sshfs yann@pve1:/srv rw",
        ])
        nms = dh.parse_network_mounts(sample)
        self.assertEqual(len(nms), 3)
        protos = {m["protocol"] for m in nms}
        self.assertEqual(protos, {"SMB", "NFS", "SSHFS"})
        self.assertTrue(any(m["mountpoint"] == "/mnt/nas/my docs" for m in nms))

    def test_eject_and_mount_fail_closed_on_internal_protected_or_lsblk_error(self):
        with mock.patch.object(dh, "_query_lsblk", return_value=(False, "", "lsblk failed")):
            r1 = dh.cmd_eject("/dev/sdb")
            self.assertFalse(r1["ok"])
            self.assertIn("Refused eject", r1["error"])

        with mock.patch.object(dh, "_query_lsblk", return_value=(True, SAMPLE_LSBLK, "")), \
             mock.patch.object(dh.shutil, "which", return_value="/usr/bin/udisksctl"):
            # Refuses internal NVMe disk
            r2 = dh.cmd_eject("/dev/nvme0n1")
            self.assertFalse(r2["ok"])
            self.assertIn("not an eligible removable", r2["error"])

            # Refuses USB disk holding protected /home mount
            r3 = dh.cmd_eject("/dev/sdc")
            self.assertFalse(r3["ok"])
            self.assertIn("not an eligible removable", r3["error"])

            # Refuses invalid path
            r4 = dh.cmd_mount("/dev/sda;echo hi")
            self.assertFalse(r4["ok"])

    def test_eject_accounts_for_secondary_mountpoints_and_partitions_beyond_display_cap(self):
        # 1. Secondary mountpoint in 'mountpoints' (including protected /home) MUST refuse eject
        multi_mp_lsblk = json.dumps({
            "blockdevices": [{
                "name": "sdb", "kname": "sdb", "path": "/dev/sdb", "type": "disk",
                "tran": "usb", "rm": True, "hotplug": True, "model": "MultiMount", "size": 64000000000,
                "children": [{
                    "name": "sdb1", "kname": "sdb1", "path": "/dev/sdb1", "type": "part",
                    "fstype": "ext4", "size": 64000000000,
                    "mountpoint": "/run/media/yann/USB",
                    "mountpoints": ["/run/media/yann/USB", "/mnt/secondary"],
                }],
            }]
        })
        with mock.patch.object(dh, "_query_lsblk", return_value=(True, multi_mp_lsblk, "")), \
             mock.patch.object(dh.shutil, "which", return_value="/usr/bin/udisksctl"), \
             mock.patch.object(dh, "_run_bounded") as run_mock:
            res = dh.cmd_eject("/dev/sdb")
            self.assertFalse(res["ok"])
            self.assertIn("multiple active mountpoints", res["error"])
            run_mock.assert_not_called()

        # 2. Disk with 15 partitions where partition #14 (beyond the 12-item UI cap) is mounted:
        #    cmd_eject MUST unmount /dev/sdb14 before powering off!
        parts_15 = []
        for i in range(1, 16):
            mp = "/run/media/yann/PART14" if i == 14 else None
            parts_15.append({
                "name": f"sdb{i}", "kname": f"sdb{i}", "path": f"/dev/sdb{i}", "type": "part",
                "fstype": "ext4", "size": 1000000000, "mountpoint": mp, "mountpoints": [mp] if mp else [None],
            })
        before_15 = json.dumps({
            "blockdevices": [{
                "name": "sdb", "kname": "sdb", "path": "/dev/sdb", "type": "disk",
                "tran": "usb", "rm": True, "hotplug": True, "model": "ManyParts", "size": 20000000000,
                "children": parts_15,
            }]
        })
        after_15 = json.dumps({
            "blockdevices": [{
                "name": "sdb", "kname": "sdb", "path": "/dev/sdb", "type": "disk",
                "tran": "usb", "rm": True, "hotplug": True, "model": "ManyParts", "size": 20000000000,
                "children": [{**p, "mountpoint": None, "mountpoints": [None]} for p in parts_15],
            }]
        })
        calls: list[list[str]] = []

        def fake_run(argv, timeout=8.0):
            calls.append(argv)
            return 0, "", ""

        with mock.patch.object(dh, "_query_lsblk", side_effect=[(True, before_15, ""), (True, after_15, ""), (True, after_15, "")]), \
             mock.patch.object(dh.shutil, "which", return_value="/usr/bin/udisksctl"), \
             mock.patch.object(dh, "_run_bounded", side_effect=fake_run):
            res2 = dh.cmd_eject("/dev/sdb")
            self.assertTrue(res2["ok"], res2)
            self.assertEqual(calls[0], ["/usr/bin/udisksctl", "unmount", "--no-user-interaction", "-b", "/dev/sdb14"])
            self.assertEqual(calls[1], ["/usr/bin/udisksctl", "power-off", "--no-user-interaction", "-b", "/dev/sdb"])

        # 3. If a mount still remains after unmount, power-off MUST be refused!
        calls.clear()
        with mock.patch.object(dh, "_query_lsblk", side_effect=[(True, before_15, ""), (True, before_15, "")]), \
             mock.patch.object(dh.shutil, "which", return_value="/usr/bin/udisksctl"), \
             mock.patch.object(dh, "_run_bounded", side_effect=fake_run):
            res3 = dh.cmd_eject("/dev/sdb")
            self.assertFalse(res3["ok"])
            self.assertIn("Refused power-off", res3["error"])
            self.assertEqual(len(calls), 1)  # unmount ran, power-off was NEVER called!

        # 4. If post-unmount lookup returns no eligible disk (e.g. protected mount appeared or disk vanished),
        #    power-off MUST fail closed and NEVER be called!
        protected_appeared = json.dumps({
            "blockdevices": [{
                "name": "sdb", "kname": "sdb", "path": "/dev/sdb", "type": "disk",
                "tran": "usb", "rm": True, "hotplug": True, "model": "ManyParts", "size": 20000000000,
                "children": [{
                    "name": "sdb1", "kname": "sdb1", "path": "/dev/sdb1", "type": "part",
                    "fstype": "ext4", "size": 1000000000, "mountpoint": "/home", "mountpoints": ["/home"],
                }],
            }]
        })
        calls.clear()
        with mock.patch.object(dh, "_query_lsblk", side_effect=[(True, before_15, ""), (True, protected_appeared, "")]), \
             mock.patch.object(dh.shutil, "which", return_value="/usr/bin/udisksctl"), \
             mock.patch.object(dh, "_run_bounded", side_effect=fake_run):
            res4 = dh.cmd_eject("/dev/sdb")
            self.assertFalse(res4["ok"])
            self.assertIn("re-verified", res4["error"])
            self.assertEqual(len(calls), 1)  # power-off NEVER called!


if __name__ == "__main__":
    unittest.main()
