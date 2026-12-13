import assert from "node:assert/strict"
import fs from "node:fs"
import path from "node:path"
import vm from "node:vm"
import { fileURLToPath } from "node:url"

const __dirname = path.dirname(fileURLToPath(import.meta.url))
const ROOT = path.resolve(__dirname, "..")

function loadModel() {
  const src = fs.readFileSync(path.join(ROOT, "DriveModel.js"), "utf8").replace(/^\s*\.pragma\s+library\s*$/m, "")
  const sandbox = {}
  vm.createContext(sandbox)
  vm.runInContext(src, sandbox, { filename: "DriveModel.js" })
  return sandbox
}

const M = loadModel()

// 1. Device & mount path sanitization
assert.equal(M.sanitizeDevPath("/dev/sdb1"), "/dev/sdb1")
assert.equal(M.sanitizeDevPath("/dev/nvme0n1p2"), "/dev/nvme0n1p2")
assert.equal(M.sanitizeDevPath("/dev/mmcblk0p1"), "/dev/mmcblk0p1")
assert.equal(M.sanitizeDevPath("/dev/sda; rm -rf /"), "")
assert.equal(M.sanitizeDevPath("/etc/passwd"), "")

assert.equal(M.sanitizeMountPath("/run/media/yann/USB"), "/run/media/yann/USB")
assert.equal(M.sanitizeMountPath("/run/../etc"), "")
assert.equal(M.sanitizeMountPath("relative/path"), "")
assert.deepEqual(Array.from(M.buildOpenTermArgs("/run/media/yann/USB")), ["xdg-terminal-exec", "--dir=/run/media/yann/USB"])
assert.equal(M.buildOpenTermArgs("../etc"), null)
assert.equal(M.formatRate(1000), "")
assert.equal(M.formatRate(148 * 1024 * 1024), "148 MB/s")
assert.equal(M.formatUsbSpeed(0), "")
assert.equal(M.formatUsbSpeed(1.5), "1.5 Mbps")
assert.equal(M.formatUsbSpeed(480), "480 Mbps")
assert.equal(M.formatUsbSpeed(5000), "5 Gbps")
assert.equal(M.formatUsbSpeed(10000), "10 Gbps")
assert.equal(M.isUsbSlow({ usbVersion: "3.20", usbSpeedMbps: 480 }), true)
assert.equal(M.isUsbSlow({ usbVersion: "3.20", usbSpeedMbps: 10000 }), false)
assert.equal(M.isUsbSlow({ usbVersion: "2.00", usbSpeedMbps: 480 }), false)

// 2. Action-bound eject confirmation
const step1 = M.resolveEjectConfirm("", "/dev/sdb")
assert.equal(step1.execute, false)
assert.equal(step1.nextArmedKey, "eject:/dev/sdb")
// Clicking a DIFFERENT drive must re-arm, NEVER execute!
const cross = M.resolveEjectConfirm(step1.nextArmedKey, "/dev/sdc")
assert.equal(cross.execute, false)
assert.equal(cross.nextArmedKey, "eject:/dev/sdc")
// Clicking same armed drive executes and clears
const step2 = M.resolveEjectConfirm(step1.nextArmedKey, "/dev/sdb")
assert.equal(step2.execute, true)
assert.equal(step2.nextArmedKey, "")

// 3. Bar state & tooltip
const demo = M.buildDemoState()
assert.equal(M.computeBarState(demo.summary, 55, 68), "active")
assert.equal(M.computeBarState({ removableCount: 0, maxTempC: 56 }, 55, 68), "warning")
assert.equal(M.computeBarState({ removableCount: 0, maxTempC: 70 }, 55, 68), "critical")
const tip = M.buildBarTooltip(demo.summary, { title: "DriveLens", usb: "%1 removable drive(s) · %2 mounted", hint: "<i>Click</i>" })
assert.ok(tip.includes("2 removable drive(s) · 1 mounted"))
assert.ok(tip.includes("&lt;i&gt;Click&lt;/i&gt;"))

// 4. Static QML safety audit
for (const fname of ["BarWidget.qml", "DrivePanelContent.qml", "DriveLensIcon.qml", "PlainText.qml"]) {
  const src = fs.readFileSync(path.join(ROOT, fname), "utf8")
  assert.ok(!src.includes("IconButton"), `${fname} must not reference non-existent IconButton`)
  assert.ok(!src.includes("pluginSettings"), `${fname} must use setting(...) not pluginSettings`)
  assert.ok(!/\bText\s*\{/.test(src) || fname === "PlainText.qml", `${fname} must use PlainText instead of raw Text`)
}

// 5. 7-locale i18n parity audit
const locales = ["en", "da", "de", "es", "fr", "ja", "pt-BR"]
const enKeys = Object.keys(JSON.parse(fs.readFileSync(path.join(ROOT, "i18n/en.json"), "utf8"))).sort()
for (const loc of locales) {
  const data = JSON.parse(fs.readFileSync(path.join(ROOT, `i18n/${loc}.json`), "utf8"))
  assert.deepEqual(Object.keys(data).sort(), enKeys, `i18n/${loc}.json keys must match en.json`)
  for (const k of enKeys) {
    assert.ok(typeof data[k] === "string" && data[k].trim().length > 0, `i18n/${loc}.json:${k} must be non-empty`)
  }
}

console.log("drive_model_test.mjs: ALL TESTS PASSED")
