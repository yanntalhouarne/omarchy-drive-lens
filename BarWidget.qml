import QtQuick
import QtQuick.Layouts
import Quickshell
import Quickshell.Io
import qs.Commons
import qs.Commons as Commons
import qs.Ui
import "DriveModel.js" as Model

// DriveLens: Unprivileged USB/removable drive safe-eject, NVMe temps, and network mounts cockpit.
BarWidget {
  id: root

  property bool popupOpen: false
  property string activeTab: "removable" // "removable" | "internal" | "network"
  property bool demoMode: false
  property string previewBarDisplay: ""

  readonly property string barDisplayMode: previewBarDisplay || String(setting("barDisplay", "icon") || "icon")
  readonly property int refreshIntervalSec: Math.max(5, Math.min(120, Math.round(Number(setting("refreshIntervalSec", 15)) || 15)))
  readonly property int warnTempC: Math.max(40, Math.min(80, Math.round(Number(setting("warnTempC", 55)) || 55)))
  readonly property int critTempC: Math.max(50, Math.min(95, Math.round(Number(setting("critTempC", 68)) || 68)))
  readonly property bool desktopNotifications: setting("desktopNotifications", false) === true

  property var toolsInfo: ({ udisksctl: true, terminal: true, udevadm: true })
  property bool pendingRefresh: false
  property int udevRetryCount: 0
  property bool destroying: false
  property var removableList: []
  property var internalList: []
  property var networkList: []
  property var summaryInfo: ({ removableCount: 0, removableMounted: 0, internalCount: 0, networkCount: 0, maxTempC: -1 })
  property var prevIoByKname: ({})
  property double prevSnapMs: 0
  property var ioRatesMap: ({})
  property string lastHotNotifySig: ""

  property bool loadingSnapshot: false
  property bool runningAction: false
  property string lastError: ""
  property string toastText: ""
  property bool toastIsError: false

  readonly property var demoData: demoMode ? Model.buildDemoState() : null
  readonly property var effectiveTools: (demoMode && demoData) ? demoData.tools : toolsInfo
  readonly property var effectiveRemovable: (demoMode && demoData) ? demoData.removable : removableList
  readonly property var effectiveInternal: (demoMode && demoData) ? demoData.internal : internalList
  readonly property var effectiveNetwork: (demoMode && demoData) ? demoData.network : networkList
  readonly property var effectiveSummary: (demoMode && demoData) ? demoData.summary : summaryInfo
  readonly property var effectiveIoRates: (demoMode && demoData) ? demoData.ioRates : ioRatesMap

  readonly property string barState: Model.computeBarState(effectiveSummary, warnTempC, critTempC)
  readonly property bool showBarPill: barDisplayMode === "pill" && !vertical

  readonly property string pluginDir: {
    var u = String(Qt.resolvedUrl("."))
    if (u.indexOf("file://") === 0) u = u.slice(7)
    return u.replace(/\/+$/, "")
  }
  readonly property string helperPath: pluginDir + "/helpers/drive_helper.py"

  implicitWidth: button.implicitWidth
  implicitHeight: button.implicitHeight

  Commons.Translations {
    id: strings
    directory: Qt.resolvedUrl("i18n").toString()
  }

  function _showToast(msg, isErr) {
    toastText = Model.truncateText(msg, 140)
    toastIsError = Boolean(isErr)
    if (toastText) toastTimer.restart()
  }

  function _persistPatch(patch) {
    var next = Model.mergeInlineSettings(root.settings, patch)
    next.id = root.moduleName
    root.settings = next
    if (root.bar && root.bar.shell && typeof root.bar.shell.updateEntryInline === "function") {
      root.bar.shell.updateEntryInline(root.moduleName, next)
    }
  }

  function setBarDisplay(mode) {
    var next = mode === "pill" ? "pill" : "icon"
    if (demoMode) {
      previewBarDisplay = next
      return
    }
    _persistPatch({ barDisplay: next })
  }

  function _applySnapshot(d) {
    if (d.tools) root.toolsInfo = d.tools
    var rem = d.removable || []
    var intl = d.internal || []
    // Compute live R/W bytes/sec delta from /proc/diskstats counters
    var nowMs = Number(d.nowMs) || 0
    var nextIo = {}
    var nextRates = {}
    var dtSec = (root.prevSnapMs > 0 && nowMs > root.prevSnapMs) ? ((nowMs - root.prevSnapMs) / 1000.0) : 0
    var allDisks = rem.concat(intl)
    for (var i = 0; i < allDisks.length; i++) {
      var dk = allDisks[i]
      if (!dk || !dk.kname) continue
      var kn = String(dk.kname)
      var rb = Number(dk.ioReadBytes) || 0
      var wb = Number(dk.ioWriteBytes) || 0
      nextIo[kn] = { r: rb, w: wb }
      var prev = root.prevIoByKname ? root.prevIoByKname[kn] : null
      if (prev && dtSec >= 0.5 && dtSec <= 180) {
        var dr = Math.max(0, rb - (Number(prev.r) || 0)) / dtSec
        var dw = Math.max(0, wb - (Number(prev.w) || 0)) / dtSec
        if (dr >= 10240 || dw >= 10240) {
          nextRates[kn] = { readBps: dr, writeBps: dw }
        }
      }
    }
    if (nowMs > 0) {
      root.prevSnapMs = nowMs
      root.prevIoByKname = nextIo
      root.ioRatesMap = nextRates
    }

    root.removableList = rem
    root.internalList = intl
    root.networkList = d.network || []
    if (d.summary) root.summaryInfo = d.summary
    root.lastError = ""

    if (root.desktopNotifications && !root.demoMode && d.summary) {
      var mt = Number(d.summary.maxTempC)
      var sig = mt >= root.critTempC ? ("hot:" + mt) : ""
      if (sig && sig !== root.lastHotNotifySig) {
        root.lastHotNotifySig = sig
        Quickshell.execDetached(["notify-send", "--app-name=DriveLens", "--", strings.t("plugin.name"), Model.truncateText(strings.t("notify.hotDrive").arg(mt), 140)])
      } else if (!sig) {
        root.lastHotNotifySig = ""
      }
    }
  }

  function open(tab) {
    if (tab) activeTab = tab
    popupOpen = true
    if (!demoMode) refreshSnapshot()
  }

  function close() {
    popupOpen = false
  }

  function refreshSnapshot() {
    if (demoMode) return
    if (snapshotProc.running) {
      pendingRefresh = true
      return
    }
    pendingRefresh = false
    loadingSnapshot = true
    snapshotProc.buf = ""
    snapshotProc.command = ["python3", "-B", helperPath, "snapshot"]
    snapshotProc.running = true
    snapshotWatchdog.restart()
  }

  function mountDevice(devPath, label) {
    var safe = Model.sanitizeDevPath(devPath)
    if (!safe) return
    if (demoMode) {
      _showToast(strings.t("toast.mounted").arg(label || safe), false)
      return
    }
    if (actionProc.running) return
    runningAction = true
    actionProc.buf = ""
    actionProc.kind = "mount"
    actionProc.label = label || safe
    actionProc.command = ["python3", "-B", helperPath, "mount", "--device", safe]
    actionProc.running = true
    actionWatchdog.restart()
  }

  function ejectDevice(diskPath, label) {
    var safe = Model.sanitizeDevPath(diskPath)
    if (!safe) return
    if (demoMode) {
      _showToast(strings.t("toast.ejected").arg(label || safe), false)
      return
    }
    if (actionProc.running) return
    runningAction = true
    actionProc.buf = ""
    actionProc.kind = "eject"
    actionProc.label = label || safe
    actionProc.command = ["python3", "-B", helperPath, "eject", "--device", safe]
    actionProc.running = true
    actionWatchdog.restart()
  }

  function openMountpoint(rawPath) {
    var safe = Model.sanitizeMountPath(rawPath)
    if (!safe) return
    if (demoMode) {
      _showToast(strings.t("toast.opened").arg(safe), false)
      return
    }
    Quickshell.execDetached(["xdg-open", safe])
    _showToast(strings.t("toast.opened").arg(safe), false)
    close()
  }

  function openMountTerminal(rawPath) {
    var argv = Model.buildOpenTermArgs(rawPath)
    if (!argv) return
    if (demoMode) {
      _showToast(strings.t("toast.opened").arg(rawPath), false)
      return
    }
    Quickshell.execDetached(argv)
    _showToast(strings.t("toast.opened").arg(rawPath), false)
    close()
  }

  Component.onCompleted: {
    if (!demoMode) refreshSnapshot()
  }

  Component.onDestruction: {
    destroying = true
    snapshotWatchdog.stop()
    actionWatchdog.stop()
    udevDebounceTimer.stop()
    udevSettleTimer.stop()
    udevRestartTimer.stop()
    if (udevMonitor.running) udevMonitor.running = false
    if (snapshotProc.running) snapshotProc.running = false
    if (actionProc.running) actionProc.running = false
  }

  // Instant USB / block-device hotplug detection via udevadm monitor
  Process {
    id: udevMonitor
    running: !root.demoMode && !root.destroying && Boolean(root.toolsInfo && root.toolsInfo.udevadm !== false)
    command: ["udevadm", "monitor", "--udev", "--subsystem-match=block"]
    stdout: SplitParser {
      onRead: function(line) {
        if (String(line).indexOf("UDEV") === 0) {
          root.udevRetryCount = 0
          udevDebounceTimer.restart()
          udevSettleTimer.restart()
        }
      }
    }
    onExited: function() {
      if (!root.demoMode && !root.destroying && Boolean(root.toolsInfo && root.toolsInfo.udevadm !== false) && root.udevRetryCount < 5) {
        root.udevRetryCount += 1
        udevRestartTimer.restart()
      }
    }
  }

  Timer { id: udevDebounceTimer; interval: 400; onTriggered: root.refreshSnapshot() }
  Timer { id: udevSettleTimer; interval: 2400; onTriggered: root.refreshSnapshot() }
  Timer { id: udevRestartTimer; interval: 8000; onTriggered: if (!root.demoMode && !root.destroying && Boolean(root.toolsInfo && root.toolsInfo.udevadm !== false) && !udevMonitor.running) udevMonitor.running = true }

  Timer {
    id: pollTimer
    interval: root.popupOpen ? 3000 : (root.refreshIntervalSec * 1000)
    repeat: true
    running: !root.demoMode
    onTriggered: root.refreshSnapshot()
  }

  Timer {
    id: snapshotWatchdog
    interval: 10000
    onTriggered: {
      if (snapshotProc.running) {
        snapshotProc.running = false
        snapshotProc.buf = ""
        root.loadingSnapshot = false
        root.lastError = strings.t("error.requestFailed")
      }
    }
  }

  Timer {
    id: actionWatchdog
    interval: 15000
    onTriggered: {
      if (actionProc.running) {
        actionProc.running = false
        actionProc.buf = ""
        root.runningAction = false
        root.lastError = strings.t("error.requestFailed")
      }
    }
  }

  Timer {
    id: toastTimer
    interval: 3200
    onTriggered: {
      root.toastText = ""
      root.toastIsError = false
    }
  }

  Process {
    id: snapshotProc
    property string buf: ""
    stdout: SplitParser { onRead: function(line) { snapshotProc.buf += line } }
    onExited: function() {
      snapshotWatchdog.stop()
      root.loadingSnapshot = false
      if (!snapshotProc.buf) return
      try {
        var d = JSON.parse(snapshotProc.buf)
        if (d && d.ok) root._applySnapshot(d)
        else if (d) root.lastError = String(d.error || strings.t("error.requestFailed"))
      } catch (e) {}
      if (root.pendingRefresh && !root.destroying) {
        root.pendingRefresh = false
        root.refreshSnapshot()
      }
    }
  }

  Process {
    id: actionProc
    property string buf: ""
    property string kind: ""
    property string label: ""
    stdout: SplitParser { onRead: function(line) { actionProc.buf += line } }
    onExited: function(code) {
      actionWatchdog.stop()
      root.runningAction = false
      var d = null
      try { d = JSON.parse(actionProc.buf || "{}") } catch (e) {}
      if (code === 0 && d && d.ok) {
        root._applySnapshot(d)
        var lbl = d.actionMessage || actionProc.label
        var msg = actionProc.kind === "eject" ? strings.t("toast.ejected").arg(lbl) : strings.t("toast.mounted").arg(lbl)
        root._showToast(msg, false)
        if (root.desktopNotifications && actionProc.kind === "eject") {
          Quickshell.execDetached(["notify-send", "--app-name=DriveLens", "--", strings.t("plugin.name"), Model.truncateText(msg, 140)])
        }
      } else {
        root.lastError = (d && d.error) ? String(d.error) : strings.t("error.requestFailed")
      }
    }
  }

  // ==================== COMPACT / PILL BAR INDICATOR ====================
  WidgetButton {
    id: button
    bar: root.bar
    text: ""
    labelVisible: false
    hasVisualContent: true
    fixedWidth: root.vertical ? -1 : Math.ceil(barContent.implicitWidth + (root.showBarPill ? Style.spaceReal(12) : Style.spaceReal(9)))
    fixedHeight: root.vertical ? Math.ceil(barContent.implicitHeight + Style.spaceReal(7)) : -1
    tooltipText: Model.buildBarTooltip(root.effectiveSummary, {
      title: strings.t("plugin.name"),
      usb: strings.t("tooltip.usb"),
      idle: strings.t("tooltip.idle"),
      hint: strings.t("tooltip.hint")
    })

    onPressed: function(mouseButton) {
      if (mouseButton === Qt.MiddleButton) {
        root.refreshSnapshot()
      } else if (mouseButton === Qt.RightButton) {
        if (root.popupOpen && root.activeTab === "internal") root.close()
        else root.open("internal")
      } else {
        if (root.popupOpen) root.close()
        else root.open("removable")
      }
    }

    Item {
      id: barContent
      anchors.centerIn: parent
      implicitWidth: root.showBarPill ? drivePill.implicitWidth : barIcon.width
      implicitHeight: root.showBarPill ? drivePill.implicitHeight : barIcon.height

      readonly property color stateCol: {
        if (root.barState === "critical") return Commons.Color.urgent
        if (root.barState === "warning") return Commons.Color.warning
        if (root.barState === "active") return Commons.Color.accent
        return root.bar ? root.bar.barForeground : Commons.Color.foreground
      }

      DriveLensIcon {
        id: barIcon
        visible: !root.showBarPill
        anchors.centerIn: parent
        width: Math.max(15, Math.round(Style.font.body + 2))
        height: width
        iconColor: barContent.stateCol
      }

      Rectangle {
        id: drivePill
        visible: root.showBarPill
        anchors.centerIn: parent
        radius: Math.min(Style.cornerRadius > 0 ? Style.cornerRadius : Style.space(4), Style.space(6))
        color: root.barState !== "idle"
          ? Qt.rgba(barContent.stateCol.r, barContent.stateCol.g, barContent.stateCol.b, 0.16)
          : Qt.rgba(Commons.Color.foreground.r, Commons.Color.foreground.g, Commons.Color.foreground.b, 0.08)
        border.width: Style.spacing.hairline
        border.color: root.barState !== "idle"
          ? Qt.rgba(barContent.stateCol.r, barContent.stateCol.g, barContent.stateCol.b, 0.55)
          : Qt.rgba(Commons.Color.foreground.r, Commons.Color.foreground.g, Commons.Color.foreground.b, 0.18)
        implicitWidth: pillRow.implicitWidth + Style.space(10)
        implicitHeight: Style.space(20)

        Row {
          id: pillRow
          anchors.centerIn: parent
          spacing: Style.space(4)

          DriveLensIcon {
            width: Math.max(13, Math.round(Style.font.bodySmall + 2))
            height: width
            iconColor: barContent.stateCol
            anchors.verticalCenter: parent.verticalCenter
          }

          PlainText {
            text: {
              var s = root.effectiveSummary || {}
              var rem = Number(s.removableCount) || 0
              if (rem > 0) return strings.t("bar.usb").arg(rem)
              var mt = Number(s.maxTempC)
              if (mt >= 0) return strings.t("bar.temp").arg(mt)
              return strings.t("bar.idle")
            }
            color: root.bar ? root.bar.barForeground : Commons.Color.foreground
            font.family: root.bar ? root.bar.fontFamily : Style.font.family
            font.pixelSize: Math.max(10, Math.round(Style.font.bodySmall))
            font.bold: true
            anchors.verticalCenter: parent.verticalCenter
          }
        }
      }
    }
  }

  // ==================== 3-TAB KEYBOARD DASHBOARD PANEL ====================
  KeyboardPanel {
    id: popup
    anchorItem: root
    bar: root.bar
    owner: root
    open: root.popupOpen
    focusTarget: panel.defaultFocusTarget
    contentWidth: popup.fittedContentWidth(Style.space(556))
    contentHeight: popup.fittedContentHeight(panel.implicitHeight)

    DrivePanelContent {
      id: panel
      width: parent.width
      open: root.popupOpen
      strings: strings
      activeTab: root.activeTab
      barDisplayMode: root.barDisplayMode
      warnTempC: root.warnTempC
      critTempC: root.critTempC
      hasUdisks: Boolean(root.effectiveTools && root.effectiveTools.udisksctl)
      hasTerminal: Boolean(root.effectiveTools && root.effectiveTools.terminal !== false)
      ioRatesMap: root.effectiveIoRates
      removableList: root.effectiveRemovable
      internalList: root.effectiveInternal
      networkList: root.effectiveNetwork
      summaryInfo: root.effectiveSummary
      loadingSnapshot: root.loadingSnapshot
      runningAction: root.runningAction
      lastError: root.lastError
      toastText: root.toastText
      toastIsError: root.toastIsError

      onTabSelected: function(tab) { root.activeTab = tab }
      onBarDisplayChanged: function(mode) { root.setBarDisplay(mode) }
      onCloseRequested: root.close()
      onRefreshRequested: root.refreshSnapshot()
      onMountRequested: function(dev, lbl) { root.mountDevice(dev, lbl) }
      onEjectRequested: function(disk, lbl) { root.ejectDevice(disk, lbl) }
      onOpenMountRequested: function(mp) { root.openMountpoint(mp) }
      onOpenTermRequested: function(mp) { root.openMountTerminal(mp) }
    }
  }
}
