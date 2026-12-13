#!/usr/bin/env python3
"""
DriveLens helper for Omarchy.

Pure Python 3 stdlib only. Unprivileged USB/removable drive safe-eject
(udisksctl), block device telemetry (lsblk -J), sysfs hwmon NVMe/SATA
temperatures, and /proc/self/mountinfo network mounts.

Security properties:
  - Fail-closed removable-drive verification before mount or eject
  - Strict block-device path allowlist regex
  - Refuses protected system mountpoints and non-removable internal disks
  - Streaming selectors subprocess capture with byte caps and deadlines
  - Zero elevated privileges and zero network requests
"""

from __future__ import annotations

import argparse
import glob
import json
import os
import re
import selectors
import shutil
import subprocess
import sys
import time
from typing import Any

MAX_OUT_BYTES = 256 * 1024
MAX_ERR_BYTES = 32 * 1024
SAFE_DEV_RE = re.compile(
    r"^/dev/(?:sd[a-z]{1,2}[0-9]*|nvme[0-9]+n[0-9]+(?:p[0-9]+)?|mmcblk[0-9]+(?:p[0-9]+)?)$"
)
SAFE_KNAME_RE = re.compile(r"^[a-z0-9]{2,20}$")
PROTECTED_MOUNTS = {
    "/", "/boot", "/boot/efi", "/efi", "/home", "/var", "/usr", "/etc", "/opt", "/nix", "[SWAP]"
}
NETWORK_FSTYPES = {"cifs", "smb3", "nfs", "nfs4", "fuse.sshfs", "fuse.rclone", "davfs", "9p"}
REMOVABLE_TRANSPORTS = {"usb", "mmc", "firewire", "ieee1394"}


def clean_text(raw: Any, max_len: int = 120) -> str:
    s = re.sub(r"[\x00-\x1f\x7f]+", " ", str("" if raw is None else raw)).strip()
    if len(s) > max_len:
        return s[: max(1, max_len - 1)] + "…"
    return s


def _terminate_and_reap(proc: subprocess.Popen[bytes]) -> None:
    try:
        proc.kill()
    except OSError:
        pass
    try:
        proc.wait(timeout=2.0)
    except (subprocess.TimeoutExpired, OSError):
        pass


def _run_bounded(
    argv: list[str],
    timeout: float = 3.0,
    max_bytes: int = MAX_OUT_BYTES,
    max_err_bytes: int = MAX_ERR_BYTES,
) -> tuple[int, str, str]:
    try:
        proc = subprocess.Popen(argv, stdout=subprocess.PIPE, stderr=subprocess.PIPE)
    except OSError as exc:
        return 127, "", clean_text(str(exc), 120)

    assert proc.stdout is not None and proc.stderr is not None
    sel = selectors.DefaultSelector()
    os.set_blocking(proc.stdout.fileno(), False)
    os.set_blocking(proc.stderr.fileno(), False)
    sel.register(proc.stdout.fileno(), selectors.EVENT_READ, data="out")
    sel.register(proc.stderr.fileno(), selectors.EVENT_READ, data="err")

    out_chunks: list[bytes] = []
    err_chunks: list[bytes] = []
    out_total = 0
    err_total = 0
    deadline = time.monotonic() + max(0.3, float(timeout))
    overflowed = False
    timed_out = False

    try:
        while sel.get_map():
            rem = deadline - time.monotonic()
            if rem <= 0:
                timed_out = True
                _terminate_and_reap(proc)
                break
            events = sel.select(timeout=min(0.15, rem))
            if not events:
                if proc.poll() is not None:
                    break
                continue
            for key, _ in events:
                try:
                    part = os.read(key.fileobj, 16384)
                except (BlockingIOError, OSError):
                    part = b""
                if not part:
                    sel.unregister(key.fileobj)
                    continue
                if key.data == "out":
                    if out_total + len(part) > max_bytes:
                        overflowed = True
                        _terminate_and_reap(proc)
                        break
                    out_chunks.append(part)
                    out_total += len(part)
                else:
                    if err_total + len(part) > max_err_bytes:
                        overflowed = True
                        _terminate_and_reap(proc)
                        break
                    err_chunks.append(part)
                    err_total += len(part)
            if overflowed:
                break
        if timed_out:
            return 124, "", "Command timed out."
        if overflowed:
            return 122, "", "Command output exceeded safety size limit."
        rc = proc.wait(timeout=max(0.2, deadline - time.monotonic()))
        return (
            int(rc),
            b"".join(out_chunks).decode("utf-8", errors="replace"),
            b"".join(err_chunks).decode("utf-8", errors="replace"),
        )
    except subprocess.TimeoutExpired:
        _terminate_and_reap(proc)
        return 124, "", "Command timed out."
    finally:
        sel.close()
        for fh in (proc.stdout, proc.stderr):
            try:
                fh.close()
            except OSError:
                pass
        if proc.poll() is None:
            _terminate_and_reap(proc)


def is_safe_dev_path(raw: str) -> bool:
    return bool(SAFE_DEV_RE.match(str(raw or "").strip()))


def _parse_int(v: Any) -> int:
    try:
        return int(float(v))
    except (TypeError, ValueError):
        return 0


def _read_sysfs_disk_temp_c(kname: str, sys_root: str = "/sys") -> int:
    """Read composite hardware temperature (°C) from sysfs hwmon for a block device."""
    kn = str(kname or "").strip()
    if not SAFE_KNAME_RE.match(kn):
        return -1
    patterns = [
        os.path.join(sys_root, "block", kn, "device", "hwmon", "hwmon*", "temp1_input"),
        os.path.join(sys_root, "block", kn, "device", "device", "hwmon", "hwmon*", "temp1_input"),
    ]
    if kn.startswith("nvme"):
        ctrl = re.sub(r"n[0-9]+(?:p[0-9]+)?$", "", kn)
        if SAFE_KNAME_RE.match(ctrl):
            patterns.append(os.path.join(sys_root, "class", "nvme", ctrl, "hwmon*", "temp1_input"))
            patterns.append(os.path.join(sys_root, "class", "nvme", ctrl, "device", "hwmon", "hwmon*", "temp1_input"))

    for pat in patterns:
        for p in sorted(glob.glob(pat))[:4]:
            try:
                with open(p, "r", encoding="utf-8") as fh:
                    milli = int(fh.read(32).strip())
                c = int(round(milli / 1000.0))
                if -20 <= c <= 130:
                    return c
            except (OSError, ValueError):
                continue
    return -1


def _read_sysfs_usb_info(kname: str, sys_root: str = "/sys") -> dict[str, Any]:
    """Walk sysfs upward from /sys/block/<kname> to find negotiated USB speed and version."""
    empty: dict[str, Any] = {"usbSpeedMbps": 0, "usbVersion": "", "usbSlow": False}
    kn = str(kname or "").strip()
    if not SAFE_KNAME_RE.match(kn):
        return empty
    real_sys = os.path.realpath(sys_root)
    start = os.path.join(sys_root, "block", kn)
    if not os.path.exists(start):
        return empty
    cur = os.path.realpath(start)
    for _ in range(16):
        try:
            if os.path.commonpath([cur, real_sys]) != real_sys:
                return empty
        except ValueError:
            return empty
        speed_path = os.path.join(cur, "speed")
        if os.path.isfile(speed_path):
            speed_mbps: float = 0.0
            version_str = ""
            try:
                with open(speed_path, "r", encoding="utf-8", errors="replace") as fh:
                    raw_s = fh.read(32).strip()
                val = float(raw_s)
                if val > 0 and val == val:
                    speed_mbps = int(val) if val.is_integer() else round(val, 1)
            except (OSError, ValueError):
                speed_mbps = 0.0
            ver_path = os.path.join(cur, "version")
            if os.path.isfile(ver_path):
                try:
                    with open(ver_path, "r", encoding="utf-8", errors="replace") as fh:
                        version_str = clean_text(fh.read(32), 12)
                except OSError:
                    version_str = ""
            ver_num = 0.0
            try:
                ver_num = float(version_str)
            except ValueError:
                ver_num = 0.0
            usb_slow = bool(ver_num >= 3.0 and speed_mbps > 0 and speed_mbps < 5000)
            return {
                "usbSpeedMbps": speed_mbps,
                "usbVersion": version_str,
                "usbSlow": usb_slow,
            }
        parent = os.path.dirname(cur)
        if parent == cur or cur == real_sys:
            break
        cur = parent
    return empty


def _collect_all_mountpoints(node: dict[str, Any]) -> list[str]:
    mps: list[str] = []
    mp = node.get("mountpoint")
    if isinstance(mp, str) and mp.strip():
        mps.append(mp.strip())
    for extra in node.get("mountpoints") or []:
        if isinstance(extra, str) and extra.strip() and extra.strip() not in mps:
            mps.append(extra.strip())
    for child in node.get("children") or []:
        if isinstance(child, dict):
            mps.extend(_collect_all_mountpoints(child))
    return mps


def _has_protected_mount(node: dict[str, Any]) -> bool:
    for mp in _collect_all_mountpoints(node):
        if mp in PROTECTED_MOUNTS:
            return True
    return False


def _is_removable_disk(disk: dict[str, Any]) -> bool:
    if _has_protected_mount(disk):
        return False
    tran = str(disk.get("tran") or "").strip().lower()
    rm = bool(disk.get("rm"))
    hotplug = bool(disk.get("hotplug"))
    return rm or hotplug or (tran in REMOVABLE_TRANSPORTS)


def parse_diskstats(raw_text: str) -> dict[str, tuple[int, int]]:
    """Parse /proc/diskstats into {kname: (read_bytes, write_bytes)} using 512-byte sectors."""
    out: dict[str, tuple[int, int]] = {}
    for line in (raw_text or "").splitlines():
        parts = line.split()
        if len(parts) < 10:
            continue
        kname = parts[2].strip()
        if not SAFE_KNAME_RE.match(kname):
            continue
        if parts[5].isdigit() and parts[9].isdigit():
            out[kname] = (int(parts[5]) * 512, int(parts[9]) * 512)
    return out


def parse_lsblk_devices(
    raw_json: str,
    sys_root: str = "/sys",
    diskstats_map: dict[str, tuple[int, int]] | None = None,
) -> tuple[list[dict[str, Any]], list[dict[str, Any]]]:
    try:
        parsed = json.loads(raw_json or "{}")
    except ValueError:
        return [], []
    bdevs = parsed.get("blockdevices") if isinstance(parsed, dict) else []
    if not isinstance(bdevs, list):
        return [], []

    removable_drives: list[dict[str, Any]] = []
    internal_drives: list[dict[str, Any]] = []

    def flatten_parts(node: dict[str, Any], parent_disk_path: str) -> list[dict[str, Any]]:
        parts: list[dict[str, Any]] = []
        children = node.get("children") or []
        if not children:
            # Whole-disk filesystem (e.g. superfloppy USB stick with no partition table)
            if node.get("fstype") or node.get("mountpoint"):
                children = [node]
        for ch in children:
            if not isinstance(ch, dict):
                continue
            ch_type = str(ch.get("type") or "").lower()
            if ch_type in ("crypt", "lvm") and ch.get("children"):
                parts.extend(flatten_parts(ch, parent_disk_path))
                continue
            if ch_type == "part" and ch.get("children"):
                parts.extend(flatten_parts(ch, parent_disk_path))
                continue
            dev_path = str(ch.get("path") or (f"/dev/{ch.get('kname', '')}" if ch.get("kname") else "")).strip()
            all_mps = _collect_all_mountpoints(ch)
            mp = str(ch.get("mountpoint") or (all_mps[0] if all_mps else "")).strip()
            fstype = clean_text(ch.get("fstype") or "", 16)
            if not fstype and not all_mps and ch is not node:
                continue
            size_b = max(0, _parse_int(ch.get("size")))
            fssize = max(0, _parse_int(ch.get("fssize"))) or size_b
            fsused = max(0, _parse_int(ch.get("fsused")))
            pct = int(round((fsused * 100.0) / fssize)) if (mp and fssize > 0 and fsused > 0) else 0
            pct = max(0, min(100, pct))
            parts.append({
                "path": dev_path,
                "parentDisk": parent_disk_path,
                "name": clean_text(ch.get("name") or os.path.basename(dev_path), 24),
                "label": clean_text(ch.get("label") or ch.get("name") or os.path.basename(dev_path), 40),
                "fstype": fstype,
                "sizeBytes": size_b,
                "usedBytes": fsused,
                "totalBytes": fssize,
                "usedPct": pct,
                "mountpoint": mp,
                "mountpoints": all_mps,
                "mounted": bool(all_mps),
                "readOnly": bool(ch.get("ro")),
                "isProtected": any(m in PROTECTED_MOUNTS for m in all_mps),
            })
        return parts

    for dev in bdevs:
        if not isinstance(dev, dict):
            continue
        dtype = str(dev.get("type") or "").lower()
        kname = str(dev.get("kname") or dev.get("name") or "").strip()
        if dtype != "disk" or kname.startswith(("loop", "zram", "ram", "sr", "fd")):
            continue
        dev_path = str(dev.get("path") or f"/dev/{kname}").strip()
        if not is_safe_dev_path(dev_path):
            continue
        tran = clean_text(dev.get("tran") or "", 12).upper()
        model = clean_text(dev.get("model") or kname, 44)
        size_b = max(0, _parse_int(dev.get("size")))
        temp_c = _read_sysfs_disk_temp_c(kname, sys_root=sys_root)
        usb_info = _read_sysfs_usb_info(kname, sys_root=sys_root) if tran == "USB" else {"usbSpeedMbps": 0, "usbVersion": "", "usbSlow": False}
        parts = flatten_parts(dev, dev_path)
        io_r, io_w = (diskstats_map or {}).get(kname, (0, 0))
        entry = {
            "path": dev_path,
            "kname": kname,
            "model": model,
            "transport": tran or ("NVME" if kname.startswith("nvme") else "DISK"),
            "sizeBytes": size_b,
            "tempC": temp_c,
            "usbSpeedMbps": usb_info["usbSpeedMbps"],
            "usbVersion": usb_info["usbVersion"],
            "usbSlow": usb_info["usbSlow"],
            "ioReadBytes": io_r,
            "ioWriteBytes": io_w,
            "removable": _is_removable_disk(dev),
            "mountedCount": sum(1 for p in parts if p["mounted"]),
            "partitions": parts[:12],
        }
        if entry["removable"]:
            removable_drives.append(entry)
        else:
            internal_drives.append(entry)

    removable_drives.sort(key=lambda d: (0 if d["mountedCount"] > 0 else 1, d["model"].lower()))
    internal_drives.sort(key=lambda d: (-(d["tempC"] if d["tempC"] >= 0 else -1), d["kname"]))
    return removable_drives, internal_drives


def _unescape_mountinfo(s: str) -> str:
    return re.sub(r"\\([0-7]{3})", lambda m: chr(int(m.group(1), 8)), s)


def parse_network_mounts(mountinfo_text: str) -> list[dict[str, Any]]:
    mounts: list[dict[str, Any]] = []
    seen_mps: set[str] = set()
    for line in (mountinfo_text or "").splitlines():
        if " - " not in line:
            continue
        left, right = line.split(" - ", 1)
        lparts = left.split()
        rparts = right.split()
        if len(lparts) < 5 or len(rparts) < 2:
            continue
        mp = _unescape_mountinfo(lparts[4])
        fstype = rparts[0].strip().lower()
        source = _unescape_mountinfo(rparts[1])
        if fstype not in NETWORK_FSTYPES or mp in seen_mps:
            continue
        seen_mps.add(mp)
        proto = "SMB" if fstype in ("cifs", "smb3") else ("NFS" if fstype.startswith("nfs") else ("SSHFS" if "sshfs" in fstype else fstype.upper()))
        mounts.append({
            "protocol": proto,
            "fstype": clean_text(fstype, 20),
            "source": clean_text(source, 84),
            "mountpoint": mp,
            "name": clean_text(os.path.basename(mp.rstrip("/")) or mp, 40),
        })
    mounts.sort(key=lambda m: (m["protocol"], m["name"].lower()))
    return mounts[:20]


def _query_lsblk() -> tuple[bool, str, str]:
    lsblk_bin = shutil.which("lsblk")
    if not lsblk_bin:
        return False, "", "lsblk is not installed."
    cols = "NAME,KNAME,PATH,PKNAME,TYPE,TRAN,RM,HOTPLUG,MODEL,LABEL,FSTYPE,SIZE,MOUNTPOINT,MOUNTPOINTS,FSUSED,FSSIZE,RO"
    rc, out, err = _run_bounded([lsblk_bin, "-J", "-b", "-o", cols], timeout=2.5)
    if rc != 0:
        return False, "", clean_text(err or "lsblk failed.", 120)
    return True, out, ""


def cmd_snapshot(
    mountinfo_path: str = "/proc/self/mountinfo",
    sys_root: str = "/sys",
    diskstats_path: str = "/proc/diskstats",
) -> dict[str, Any]:
    ok, raw_lsblk, err = _query_lsblk()
    if not ok:
        return {"ok": False, "error": err, "removable": [], "internal": [], "network": [], "summary": {}}

    ds_map: dict[str, tuple[int, int]] = {}
    try:
        with open(diskstats_path, "r", encoding="utf-8", errors="replace") as fh:
            ds_map = parse_diskstats(fh.read(256 * 1024))
    except OSError:
        ds_map = {}

    removable, internal = parse_lsblk_devices(raw_lsblk, sys_root=sys_root, diskstats_map=ds_map)
    net_mounts: list[dict[str, Any]] = []
    try:
        with open(mountinfo_path, "r", encoding="utf-8", errors="replace") as fh:
            net_mounts = parse_network_mounts(fh.read(256 * 1024))
    except OSError:
        net_mounts = []

    all_temps = [d["tempC"] for d in (removable + internal) if d["tempC"] >= 0]
    max_temp = max(all_temps) if all_temps else -1
    mounted_rem = sum(d["mountedCount"] for d in removable)

    return {
        "ok": True,
        "nowMs": int(time.monotonic() * 1000),
        "tools": {
            "udisksctl": bool(shutil.which("udisksctl")),
            "terminal": bool(shutil.which("xdg-terminal-exec")),
            "udevadm": bool(shutil.which("udevadm")),
        },
        "removable": removable,
        "internal": internal,
        "network": net_mounts,
        "summary": {
            "removableCount": len(removable),
            "removableMounted": mounted_rem,
            "internalCount": len(internal),
            "networkCount": len(net_mounts),
            "maxTempC": max_temp,
        },
    }


def _node_dev_path(node: dict[str, Any]) -> str:
    p = str(node.get("path") or "").strip()
    if p:
        return p
    kn = str(node.get("kname") or node.get("name") or "").strip()
    return f"/dev/{kn}" if kn else ""


def _node_own_mountpoints(node: dict[str, Any]) -> list[str]:
    mps: list[str] = []
    mp = node.get("mountpoint")
    if isinstance(mp, str) and mp.strip():
        mps.append(mp.strip())
    for extra in node.get("mountpoints") or []:
        if isinstance(extra, str) and extra.strip() and extra.strip() not in mps:
            mps.append(extra.strip())
    return mps


def _find_raw_removable_disk(dev_path: str, lsblk_raw: str) -> tuple[dict[str, Any] | None, dict[str, Any] | None]:
    """Locate (raw_disk_node, matching_node) strictly from the full uncapped lsblk tree."""
    try:
        parsed = json.loads(lsblk_raw or "{}")
    except ValueError:
        return None, None
    bdevs = parsed.get("blockdevices") if isinstance(parsed, dict) else []
    if not isinstance(bdevs, list):
        return None, None

    def find_descendant(node: dict[str, Any]) -> dict[str, Any] | None:
        if _node_dev_path(node) == dev_path:
            return node
        for ch in node.get("children") or []:
            if isinstance(ch, dict):
                hit = find_descendant(ch)
                if hit is not None:
                    return hit
        return None

    for dev in bdevs:
        if not isinstance(dev, dict):
            continue
        if str(dev.get("type") or "").lower() != "disk":
            continue
        kname = str(dev.get("kname") or dev.get("name") or "").strip()
        if kname.startswith(("loop", "zram", "ram", "sr", "fd")):
            continue
        disk_path = _node_dev_path(dev)
        if not is_safe_dev_path(disk_path):
            continue
        hit = find_descendant(dev)
        if hit is not None:
            if not _is_removable_disk(dev):
                return None, None
            return dev, hit
    return None, None


def _collect_all_mounted_nodes(raw_disk: dict[str, Any]) -> list[tuple[str, list[str], str]]:
    """Collect every mounted node across the entire uncapped disk hierarchy (bottom-up)."""
    mounted: list[tuple[str, list[str], str]] = []

    def walk(node: dict[str, Any]) -> None:
        for ch in node.get("children") or []:
            if isinstance(ch, dict):
                walk(ch)
        mps = _node_own_mountpoints(node)
        if mps:
            mounted.append((_node_dev_path(node), mps, str(node.get("type") or "").lower()))

    walk(raw_disk)
    return mounted


def cmd_mount(dev_path: str) -> dict[str, Any]:
    target = str(dev_path or "").strip()
    if not is_safe_dev_path(target):
        return {"ok": False, "error": "Invalid block device path."}
    udisks = shutil.which("udisksctl")
    if not udisks:
        return {"ok": False, "error": "udisksctl is not installed."}

    # Fail closed: live uncapped lsblk verification that target belongs to a removable drive
    ok, raw_lsblk, err = _query_lsblk()
    if not ok:
        return {"ok": False, "error": f"Refused mount: {err}"}
    raw_disk, hit_node = _find_raw_removable_disk(target, raw_lsblk)
    if not raw_disk or not hit_node or _has_protected_mount(raw_disk):
        return {"ok": False, "error": "Refused mount: device is not an eligible removable drive."}

    rc, _, uerr = _run_bounded([udisks, "mount", "--no-user-interaction", "-b", target], timeout=8.0)
    if rc != 0:
        return {"ok": False, "error": clean_text(uerr or "Mount failed.", 140)}
    snap = cmd_snapshot()
    snap["actionMessage"] = target
    return snap


def cmd_eject(disk_or_part_path: str) -> dict[str, Any]:
    target = str(disk_or_part_path or "").strip()
    if not is_safe_dev_path(target):
        return {"ok": False, "error": "Invalid block device path."}
    udisks = shutil.which("udisksctl")
    if not udisks:
        return {"ok": False, "error": "udisksctl is not installed."}

    # Fail closed: inspect the FULL uncapped lsblk tree (including all secondary mountpoints)
    ok, raw_lsblk, err = _query_lsblk()
    if not ok:
        return {"ok": False, "error": f"Refused eject: {err}"}
    raw_disk, _ = _find_raw_removable_disk(target, raw_lsblk)
    if not raw_disk:
        return {"ok": False, "error": "Refused eject: device is not an eligible removable drive."}
    if _has_protected_mount(raw_disk):
        return {"ok": False, "error": "Refused eject: drive contains a protected system mountpoint."}

    disk_path = _node_dev_path(raw_disk)
    disk_label = clean_text(raw_disk.get("model") or raw_disk.get("kname") or disk_path, 44)
    mounted_nodes = _collect_all_mounted_nodes(raw_disk)

    # Refuse if any mounted descendant is an encrypted/LVM/non-allowlisted device we cannot safely unmount
    for mpath, mps, mtype in mounted_nodes:
        if not is_safe_dev_path(mpath) or mtype in ("crypt", "lvm"):
            return {"ok": False, "error": f"Refused eject: mounted volume {clean_text(mpath or mps[0], 48)} requires manual unmount."}
        if len(mps) > 1:
            return {"ok": False, "error": f"Refused eject: {clean_text(mpath, 32)} has multiple active mountpoints ({len(mps)})."}

    # Unmount every single mounted node across the entire uncapped hierarchy
    for mpath, _, _ in mounted_nodes:
        rc, _, uerr = _run_bounded([udisks, "unmount", "--no-user-interaction", "-b", mpath], timeout=8.0)
        if rc != 0:
            return {"ok": False, "error": clean_text(uerr or f"Could not unmount {mpath}.", 140)}

    # Post-unmount fail-closed check: re-query lsblk and refuse power-off if lookup fails or ANY mount remains!
    ok_post, raw_post, post_err = _query_lsblk()
    if not ok_post:
        return {"ok": False, "error": f"Refused power-off: could not verify unmounts ({post_err})."}
    fresh_disk, _ = _find_raw_removable_disk(disk_path, raw_post)
    if fresh_disk is None:
        return {"ok": False, "error": "Refused power-off: target drive could not be re-verified as an eligible removable disk."}
    remaining = _collect_all_mountpoints(fresh_disk)
    if remaining:
        return {"ok": False, "error": f"Refused power-off: filesystem still mounted at {clean_text(remaining[0], 64)}."}

    # Safely power off parent removable disk
    rc_po, _, po_err = _run_bounded([udisks, "power-off", "--no-user-interaction", "-b", disk_path], timeout=8.0)
    if rc_po != 0:
        snap = cmd_snapshot()
        snap["warning"] = clean_text(po_err, 120)
        snap["actionMessage"] = disk_label
        return snap

    snap = cmd_snapshot()
    snap["actionMessage"] = disk_label
    return snap


def main(argv: list[str]) -> int:
    parser = argparse.ArgumentParser(prog="drive_helper.py", add_help=False)
    sub = parser.add_subparsers(dest="cmd")
    sub.add_parser("snapshot")
    p_mnt = sub.add_parser("mount")
    p_mnt.add_argument("--device", required=True)
    p_ej = sub.add_parser("eject")
    p_ej.add_argument("--device", required=True)

    try:
        ns = parser.parse_args(argv)
    except SystemExit:
        print(json.dumps({"ok": False, "error": "Invalid arguments."}))
        return 1

    if ns.cmd == "snapshot":
        res = cmd_snapshot()
    elif ns.cmd == "mount":
        res = cmd_mount(ns.device)
    elif ns.cmd == "eject":
        res = cmd_eject(ns.device)
    else:
        res = {"ok": False, "error": "Unknown command."}

    print(json.dumps(res, ensure_ascii=False))
    return 0 if res.get("ok") else 1


if __name__ == "__main__":
    raise SystemExit(main(sys.argv[1:]))
