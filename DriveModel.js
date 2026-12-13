.pragma library

var SAFE_DEV_RE = /^\/dev\/(?:sd[a-z]{1,2}[0-9]*|nvme[0-9]+n[0-9]+(?:p[0-9]+)?|mmcblk[0-9]+(?:p[0-9]+)?)$/

function isList(v) {
  return Array.isArray(v) || Boolean(v && typeof v === "object" && typeof v.length === "number")
}

function toArray(v) {
  if (!isList(v)) return []
  var out = []
  for (var i = 0; i < v.length; i++) out.push(v[i])
  return out
}

function truncateText(raw, maxLen) {
  var limit = maxLen > 0 ? maxLen : 120
  var s = String(raw === undefined || raw === null ? "" : raw)
    .replace(/[\x00-\x1f\x7f]+/g, " ")
    .trim()
  if (s.length <= limit) return s
  return s.slice(0, Math.max(1, limit - 1)) + "…"
}

function neutralizeMarkup(raw, maxLen) {
  var clean = truncateText(raw, maxLen || 160)
  return clean
    .replace(/&/g, "&amp;")
    .replace(/</g, "&lt;")
    .replace(/>/g, "&gt;")
    .replace(/"/g, "&quot;")
    .replace(/'/g, "&#39;")
}

function mergeInlineSettings(current, patch) {
  var out = {}
  if (current && typeof current === "object") {
    var keys = Object.keys(current)
    for (var i = 0; i < keys.length; i++) out[keys[i]] = current[keys[i]]
  }
  if (patch && typeof patch === "object") {
    var pkeys = Object.keys(patch)
    for (var j = 0; j < pkeys.length; j++) out[pkeys[j]] = patch[pkeys[j]]
  }
  return out
}

function sanitizeMountPath(raw) {
  var s = String(raw || "").trim()
  if (!s || s.charAt(0) !== "/" || /[\x00-\x1f\x7f]/.test(s)) return ""
  if (s.indexOf("/../") !== -1 || /\/\.\.$/.test(s)) return ""
  return s
}

function sanitizeDevPath(raw) {
  var s = String(raw || "").trim()
  return SAFE_DEV_RE.test(s) ? s : ""
}

function ejectConfirmKey(diskPath) {
  var p = sanitizeDevPath(diskPath)
  return p ? ("eject:" + p) : ""
}

function resolveEjectConfirm(armedKey, diskPath) {
  var key = ejectConfirmKey(diskPath)
  if (!key) return { execute: false, nextArmedKey: "" }
  if (armedKey === key) return { execute: true, nextArmedKey: "" }
  return { execute: false, nextArmedKey: key }
}

function buildOpenTermArgs(mountPath) {
  var p = sanitizeMountPath(mountPath)
  if (!p) return null
  return ["xdg-terminal-exec", "--dir=" + p]
}

function formatRate(bytesPerSec) {
  var b = Number(bytesPerSec) || 0
  if (b < 10240) return "" // < 10 KiB/s -> idle
  if (b >= 1024 * 1024 * 1024) return (b / (1024 * 1024 * 1024)).toFixed(1) + " GB/s"
  if (b >= 1024 * 1024) return (b >= 100 * 1024 * 1024 ? Math.round(b / (1024 * 1024)) : (b / (1024 * 1024)).toFixed(1)) + " MB/s"
  return Math.round(b / 1024) + " KB/s"
}

function formatUsbSpeed(mbps) {
  var n = Number(mbps) || 0
  if (n <= 0) return ""
  if (n === 1.5) return "1.5 Mbps"
  if (n < 1000) return Math.round(n) + " Mbps"
  var gbps = n / 1000
  return (gbps === Math.floor(gbps) ? String(gbps) : gbps.toFixed(1)) + " Gbps"
}

function isUsbSlow(drive) {
  if (!drive || typeof drive !== "object") return false
  if (drive.usbSlow === true) return true
  var ver = parseFloat(drive.usbVersion)
  var spd = Number(drive.usbSpeedMbps) || 0
  return isFinite(ver) && ver >= 3 && spd > 0 && spd < 5000
}

function formatBytes(rawBytes) {
  var b = Number(rawBytes) || 0
  if (b <= 0) return "0 B"
  var units = ["B", "KiB", "MiB", "GiB", "TiB", "PiB"]
  var idx = 0
  while (b >= 1024 && idx < units.length - 1) {
    b /= 1024
    idx++
  }
  return (b >= 100 || idx === 0 ? Math.round(b) : b.toFixed(1)) + " " + units[idx]
}

function computeBarState(summary, warnTempC, critTempC) {
  var s = summary || {}
  var maxT = Number(s.maxTempC)
  if (maxT >= (Number(critTempC) || 68)) return "critical"
  if (maxT >= (Number(warnTempC) || 55)) return "warning"
  if ((Number(s.removableCount) || 0) > 0) return "active"
  return "idle"
}

function buildBarTooltip(summary, labels) {
  var s = summary || {}
  var L = labels || {}
  var lines = [neutralizeMarkup(L.title || "DriveLens", 48)]
  var rem = Number(s.removableCount) || 0
  if (rem > 0) {
    lines.push(neutralizeMarkup(
      String(L.usb || "%1 removable drive(s) · %2 mounted")
        .replace("%1", String(rem))
        .replace("%2", String(Number(s.removableMounted) || 0)),
      100
    ))
  } else {
    var maxT = Number(s.maxTempC)
    lines.push(neutralizeMarkup(
      String(L.idle || "%1 internal drives · max %2°C")
        .replace("%1", String(Number(s.internalCount) || 0))
        .replace("%2", maxT >= 0 ? String(maxT) : "—"),
      100
    ))
  }
  if (L.hint) lines.push(neutralizeMarkup(L.hint, 120))
  return lines.join("\n")
}

function buildDemoState() {
  var GiB = 1024 * 1024 * 1024
  var TiB = 1024 * GiB
  return {
    tools: { udisksctl: true, terminal: true, udevadm: true },
    ioRates: {
      sdb: { readBps: 0, writeBps: 148 * 1024 * 1024 },
      nvme0n1: { readBps: 42 * 1024 * 1024, writeBps: 18 * 1024 * 1024 }
    },
    removable: [
      {
        path: "/dev/sdb", kname: "sdb", model: "SanDisk Extreme Pro 1TB", transport: "USB",
        sizeBytes: TiB, tempC: 34, usbSpeedMbps: 10000, usbVersion: "3.20", usbSlow: false, removable: true, mountedCount: 1,
        partitions: [
          {
            path: "/dev/sdb1", parentDisk: "/dev/sdb", name: "sdb1", label: "BACKUPS_SSD",
            fstype: "exfat", sizeBytes: TiB, usedBytes: Math.round(412 * GiB), totalBytes: TiB,
            usedPct: 40, mountpoint: "/run/media/yann/BACKUPS_SSD", mounted: true, readOnly: false, isProtected: false
          }
        ]
      },
      {
        path: "/dev/sdc", kname: "sdc", model: "Kingston DataTraveler 64GB", transport: "USB",
        sizeBytes: 64 * GiB, tempC: -1, usbSpeedMbps: 480, usbVersion: "3.20", usbSlow: true, removable: true, mountedCount: 0,
        partitions: [
          {
            path: "/dev/sdc1", parentDisk: "/dev/sdc", name: "sdc1", label: "ARCH_ISO",
            fstype: "vfat", sizeBytes: 64 * GiB, usedBytes: 0, totalBytes: 64 * GiB,
            usedPct: 0, mountpoint: "", mounted: false, readOnly: false, isProtected: false
          }
        ]
      }
    ],
    internal: [
      {
        path: "/dev/nvme0n1", kname: "nvme0n1", model: "Samsung 990 PRO 2TB", transport: "NVME",
        sizeBytes: 2 * TiB, tempC: 42, removable: false, mountedCount: 2,
        partitions: [
          { path: "/dev/nvme0n1p2", parentDisk: "/dev/nvme0n1", name: "nvme0n1p2", label: "omarchy-root", fstype: "btrfs", sizeBytes: Math.round(1.86 * TiB), usedBytes: Math.round(640 * GiB), totalBytes: Math.round(1.86 * TiB), usedPct: 34, mountpoint: "/", mounted: true, readOnly: false, isProtected: true }
        ]
      },
      {
        path: "/dev/nvme1n1", kname: "nvme1n1", model: "WD Black SN850X 1TB", transport: "NVME",
        sizeBytes: TiB, tempC: 47, removable: false, mountedCount: 1,
        partitions: [
          { path: "/dev/nvme1n1p1", parentDisk: "/dev/nvme1n1", name: "nvme1n1p1", label: "Games", fstype: "ext4", sizeBytes: TiB, usedBytes: Math.round(710 * GiB), totalBytes: TiB, usedPct: 69, mountpoint: "/mnt/games", mounted: true, readOnly: false, isProtected: false }
        ]
      }
    ],
    network: [
      { protocol: "SMB", fstype: "smb3", source: "//truenas.local/Media", mountpoint: "/mnt/nas/media", name: "media" },
      { protocol: "NFS", fstype: "nfs4", source: "10.243.232.9:/mnt/tank/backups", mountpoint: "/mnt/nas/backups", name: "backups" },
      { protocol: "SSHFS", fstype: "fuse.sshfs", source: "yann@pve1:/srv/isos", mountpoint: "/mnt/pve-isos", name: "pve-isos" }
    ],
    summary: {
      removableCount: 2,
      removableMounted: 1,
      internalCount: 2,
      networkCount: 3,
      maxTempC: 47
    }
  }
}
