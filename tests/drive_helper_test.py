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


if __name__ == "__main__":
    unittest.main()
