import QtQuick
import QtQuick.Layouts
import qs.Commons
import qs.Commons as Commons
import qs.Ui
import "DriveModel.js" as Model

// 3-tab USB/Removable Drive Safe-Eject, NVMe Temps & Network Mounts Cockpit:
//   1. Removable — USB/SD drives with 1-click Mount/Open and 2-click action-bound Confirm Eject
//   2. Internal  — NVMe/SATA drives with sysfs hwmon thermal chips and partition usage bars
//   3. Network   — Active SMB, NFS, and SSHFS network mounts with 1-click Open
Item {
  id: popup

  required property var strings
  property bool open: false
  property string activeTab: "removable"
  property string barDisplayMode: "icon"
  property int warnTempC: 55
  property int critTempC: 68
  property bool hasUdisks: true
  property bool hasTerminal: true
  property var ioRatesMap: ({})

  property var removableList: []
  property var internalList: []
  property var networkList: []
  property var summaryInfo: ({ removableCount: 0, removableMounted: 0, internalCount: 0, networkCount: 0, maxTempC: -1 })

  property bool loadingSnapshot: false
  property bool runningAction: false
  property string lastError: ""
  property string toastText: ""
  property bool toastIsError: false

  // Action-bound 2-click eject confirmation ("eject:/dev/sdX")
  property string armedEjectKey: ""

  signal tabSelected(string tab)
  signal barDisplayChanged(string mode)
  signal closeRequested()
  signal refreshRequested()
  signal mountRequested(string devPath, string label)
  signal ejectRequested(string diskPath, string label)
  signal openMountRequested(string mountpoint)
  signal openTermRequested(string mountpoint)

  implicitWidth: Style.space(556)
  implicitHeight: mainCol.implicitHeight
  readonly property alias defaultFocusTarget: keySink

  readonly property color fg: Commons.Color.popups.text
  readonly property color muted: Commons.Color.muted
  readonly property color accent: Commons.Color.accent
  readonly property color warnCol: Commons.Color.warning
  readonly property color critCol: Commons.Color.urgent
  readonly property color okCol: "#34d399"
  readonly property color cardBg: Qt.rgba(fg.r, fg.g, fg.b, 0.04)
  readonly property color cardBorder: Qt.rgba(fg.r, fg.g, fg.b, 0.11)

  onRemovableListChanged: armedEjectKey = ""
  onActiveTabChanged: armedEjectKey = ""
  onOpenChanged: if (!open) armedEjectKey = ""

  function _cardRadius() {
    var cr = Style.cornerRadius
    if (cr <= 0) return Style.space(4)
    return Math.min(cr, Style.space(8))
  }

  function _tempColor(t) {
    var v = Number(t)
    if (v < 0) return muted
    if (v >= critTempC) return critCol
    if (v >= warnTempC) return warnCol
    return okCol
  }

  function _usageColor(pct) {
    var v = Number(pct) || 0
    if (v >= 95) return critCol
    if (v >= 85) return warnCol
    return accent
  }

  function _ioLabel(kname) {
    var rec = (ioRatesMap && kname) ? ioRatesMap[String(kname)] : null
    if (!rec) return ""
    var r = Model.formatRate(rec.readBps)
    var w = Model.formatRate(rec.writeBps)
    if (r && w) return "R " + r + " · W " + w
    if (w) return "W " + w
    if (r) return "R " + r
    return ""
  }

  function _handleEjectClick(diskPath, modelLabel) {
    var res = Model.resolveEjectConfirm(armedEjectKey, diskPath)
    armedEjectKey = res.nextArmedKey
    if (res.execute) {
      popup.ejectRequested(diskPath, modelLabel)
    }
  }

  Item {
    id: keySink
    focus: popup.open
    Keys.onPressed: function(event) {
      if (event.key === Qt.Key_Escape) {
        if (popup.armedEjectKey) { popup.armedEjectKey = ""; event.accepted = true }
        else { popup.closeRequested(); event.accepted = true }
      } else if (event.key === Qt.Key_1) {
        popup.tabSelected("removable"); event.accepted = true
      } else if (event.key === Qt.Key_2) {
        popup.tabSelected("internal"); event.accepted = true
      } else if (event.key === Qt.Key_3) {
        popup.tabSelected("network"); event.accepted = true
      } else if (event.key === Qt.Key_R && !(event.modifiers & Qt.ControlModifier)) {
        popup.refreshRequested(); event.accepted = true
      }
    }
  }

  Column {
    id: mainCol
    width: parent.width
    spacing: Style.space(8)

    // ==================== HEADER ====================
    RowLayout {
      width: parent.width
      spacing: Style.space(6)

      DriveLensIcon {
        Layout.preferredWidth: Style.space(18)
        Layout.preferredHeight: Style.space(18)
        iconColor: {
          var st = Model.computeBarState(popup.summaryInfo, popup.warnTempC, popup.critTempC)
          if (st === "critical") return popup.critCol
          if (st === "warning") return popup.warnCol
          if (st === "active") return popup.accent
          return popup.fg
        }
        Layout.alignment: Qt.AlignVCenter
      }

      Column {
        Layout.fillWidth: true
        Layout.minimumWidth: Style.space(96)
        spacing: 1
        PlainText {
          width: parent.width
          elide: Text.ElideRight
          text: strings.t("plugin.name")
          color: popup.fg
          font.family: Style.font.family
          font.pixelSize: Style.font.body
          font.bold: true
        }
        PlainText {
          width: parent.width
          elide: Text.ElideRight
          text: {
            var s = popup.summaryInfo || {}
            var rem = Number(s.removableCount) || 0
            var intl = Number(s.internalCount) || 0
            return rem > 0
              ? strings.t("header.removable").arg(rem).arg(intl)
              : strings.t("header.idle").arg(intl)
          }
          color: popup.muted
          font.family: Style.font.family
          font.pixelSize: Style.font.caption
        }
      }

      // 3-tab strip
      Rectangle {
        radius: popup._cardRadius()
        color: popup.cardBg
        border.width: Style.spacing.hairline
        border.color: popup.cardBorder
        implicitWidth: tabRow.implicitWidth + Style.space(4)
        implicitHeight: Style.space(26)

        Row {
          id: tabRow
          anchors.centerIn: parent
          spacing: Style.space(2)

          Repeater {
            model: [
              { id: "removable", glyph: "󱊟", label: strings.t("tab.removable") },
              { id: "internal", glyph: "󰋊", label: strings.t("tab.internal") },
              { id: "network", glyph: "󰛳", label: strings.t("tab.network") }
            ]
            delegate: Rectangle {
              required property var modelData
              readonly property bool active: popup.activeTab === modelData.id
              radius: Math.max(2, popup._cardRadius() - 2)
              color: active ? Qt.rgba(popup.accent.r, popup.accent.g, popup.accent.b, 0.22) : "transparent"
              implicitWidth: tabLblRow.implicitWidth + Style.space(9)
              implicitHeight: Style.space(22)

              Row {
                id: tabLblRow
                anchors.centerIn: parent
                spacing: Style.space(4)
                PlainText { text: modelData.glyph; color: active ? popup.accent : popup.muted; font.family: Style.font.family; font.pixelSize: Style.font.caption; anchors.verticalCenter: parent.verticalCenter }
                PlainText { text: modelData.label; color: active ? popup.fg : popup.muted; font.family: Style.font.family; font.pixelSize: Style.font.caption; font.bold: active; anchors.verticalCenter: parent.verticalCenter }
              }

              MouseArea {
                anchors.fill: parent
                cursorShape: Qt.PointingHandCursor
                onClicked: popup.tabSelected(modelData.id)
              }
            }
          }
        }
      }

      // Inline Icon / Pill toggle
      Rectangle {
        radius: Math.max(2, popup._cardRadius() - 2)
        color: popup.cardBg
        border.width: Style.spacing.hairline
        border.color: popup.cardBorder
        implicitWidth: bdTxt.implicitWidth + Style.space(9)
        implicitHeight: Style.space(24)
        PlainText {
          id: bdTxt
          anchors.centerIn: parent
          text: popup.barDisplayMode === "pill" ? strings.t("action.barPill") : strings.t("action.barIcon")
          color: popup.muted
          font.family: Style.font.family
          font.pixelSize: Math.max(9, Style.font.caption - 1)
          font.bold: true
        }
        MouseArea {
          anchors.fill: parent
          cursorShape: Qt.PointingHandCursor
          onClicked: popup.barDisplayChanged(popup.barDisplayMode === "pill" ? "icon" : "pill")
        }
      }

      Button {
        text: ""
        iconText: "󰑐"
        iconSize: Style.font.bodySmall
        bordered: true
        horizontalPadding: Style.space(6)
        verticalPadding: Style.space(3)
        tooltipText: Model.neutralizeMarkup(strings.t("action.refresh"))
        foreground: popup.loadingSnapshot ? popup.accent : popup.muted
        accent: popup.accent
        onClicked: popup.refreshRequested()
      }
    }

    // ==================== TOAST / ERROR BANNER ====================
    Rectangle {
      visible: Boolean(popup.toastText || popup.lastError)
      width: parent.width
      implicitHeight: bannerTxt.implicitHeight + Style.space(10)
      radius: popup._cardRadius()
      color: (popup.toastIsError || (!popup.toastText && popup.lastError))
        ? Qt.rgba(popup.critCol.r, popup.critCol.g, popup.critCol.b, 0.14)
        : Qt.rgba(popup.accent.r, popup.accent.g, popup.accent.b, 0.14)
      border.width: Style.spacing.hairline
      border.color: (popup.toastIsError || (!popup.toastText && popup.lastError))
        ? Qt.rgba(popup.critCol.r, popup.critCol.g, popup.critCol.b, 0.45)
        : Qt.rgba(popup.accent.r, popup.accent.g, popup.accent.b, 0.45)

      PlainText {
        id: bannerTxt
        anchors.left: parent.left
        anchors.right: parent.right
        anchors.verticalCenter: parent.verticalCenter
        anchors.margins: Style.space(8)
        wrapMode: Text.WordWrap
        text: popup.toastText || popup.lastError
        color: popup.fg
        font.family: Style.font.family
        font.pixelSize: Style.font.caption
      }
    }

    // ==================== TAB 1: REMOVABLE DRIVES ====================
    Column {
      visible: popup.activeTab === "removable"
      width: parent.width
      spacing: Style.space(6)

      Rectangle {
        visible: Model.toArray(popup.removableList).length === 0
        width: parent.width
        implicitHeight: Style.space(62)
        radius: popup._cardRadius()
        color: popup.cardBg
        border.width: Style.spacing.hairline
        border.color: popup.cardBorder
        PlainText {
          anchors.centerIn: parent
          text: strings.t("removable.empty")
          color: popup.muted
          font.family: Style.font.family
          font.pixelSize: Style.font.caption
        }
      }

      Column {
        visible: Model.toArray(popup.removableList).length > 0
        width: parent.width
        spacing: Style.space(6)

        Repeater {
          model: Model.toArray(popup.removableList).slice(0, 6)
          delegate: Rectangle {
            id: remCard
            required property var modelData
            readonly property bool armed: popup.armedEjectKey === Model.ejectConfirmKey(modelData.path)
            width: parent.width
            implicitHeight: remCol.implicitHeight + Style.space(14)
            radius: Math.max(2, popup._cardRadius() - 2)
            color: remCard.armed
              ? Qt.rgba(popup.warnCol.r, popup.warnCol.g, popup.warnCol.b, 0.08)
              : popup.cardBg
            border.width: Style.spacing.hairline
            border.color: remCard.armed
              ? Qt.rgba(popup.warnCol.r, popup.warnCol.g, popup.warnCol.b, 0.50)
              : (Number(modelData.mountedCount) > 0 ? Qt.rgba(popup.accent.r, popup.accent.g, popup.accent.b, 0.30) : popup.cardBorder)

            Column {
              id: remCol
              anchors.left: parent.left
              anchors.right: parent.right
              anchors.verticalCenter: parent.verticalCenter
              anchors.margins: Style.space(8)
              spacing: Style.space(5)

              // Disk header + action-bound Eject button
              RowLayout {
                width: parent.width
                spacing: Style.space(6)

                Rectangle {
                  readonly property string speedLbl: Model.formatUsbSpeed(remCard.modelData.usbSpeedMbps)
                  readonly property bool slowUsb: Model.isUsbSlow(remCard.modelData)
                  radius: Style.space(3)
                  color: slowUsb
                    ? Qt.rgba(popup.warnCol.r, popup.warnCol.g, popup.warnCol.b, 0.18)
                    : Qt.rgba(popup.accent.r, popup.accent.g, popup.accent.b, 0.16)
                  border.width: slowUsb ? Style.spacing.hairline : 0
                  border.color: Qt.rgba(popup.warnCol.r, popup.warnCol.g, popup.warnCol.b, 0.50)
                  implicitWidth: trTxt.implicitWidth + Style.space(8)
                  implicitHeight: Style.space(16)
                  PlainText {
                    id: trTxt
                    anchors.centerIn: parent
                    text: parent.speedLbl ? (remCard.modelData.transport + " · " + parent.speedLbl) : remCard.modelData.transport
                    color: parent.slowUsb ? popup.warnCol : popup.accent
                    font.family: Style.font.family
                    font.pixelSize: Math.max(8, Style.font.caption - 2)
                    font.bold: true
                  }
                }

                PlainText {
                  Layout.fillWidth: true
                  elide: Text.ElideRight
                  text: remCard.modelData.model + " · " + Model.formatBytes(remCard.modelData.sizeBytes)
                  color: popup.fg
                  font.family: Style.font.family
                  font.pixelSize: Style.font.caption
                  font.bold: true
                }

                Rectangle {
                  visible: Boolean(popup._ioLabel(remCard.modelData.kname))
                  radius: Style.space(3)
                  color: Qt.rgba(popup.warnCol.r, popup.warnCol.g, popup.warnCol.b, 0.16)
                  border.width: Style.spacing.hairline
                  border.color: Qt.rgba(popup.warnCol.r, popup.warnCol.g, popup.warnCol.b, 0.45)
                  implicitWidth: rioTxt.implicitWidth + Style.space(8)
                  implicitHeight: Style.space(16)
                  PlainText { id: rioTxt; anchors.centerIn: parent; text: popup._ioLabel(remCard.modelData.kname); color: popup.warnCol; font.family: Style.font.family; font.pixelSize: Math.max(8, Style.font.caption - 2); font.bold: true }
                }

                Button {
                  visible: remCard.armed
                  text: strings.t("action.cancel")
                  fontSize: Math.max(8, Style.font.caption - 2)
                  bordered: true
                  horizontalPadding: Style.space(6)
                  verticalPadding: Style.space(1)
                  foreground: popup.muted
                  accent: popup.accent
                  onClicked: popup.armedEjectKey = ""
                }

                Button {
                  visible: popup.hasUdisks
                  text: remCard.armed
                    ? strings.t("action.confirmEject").arg(Model.truncateText(remCard.modelData.kname || remCard.modelData.model, 16))
                    : strings.t("action.eject")
                  fontSize: Math.max(9, Style.font.caption - 1)
                  bordered: true
                  horizontalPadding: Style.space(7)
                  verticalPadding: Style.space(1)
                  foreground: remCard.armed ? popup.warnCol : popup.fg
                  accent: remCard.armed ? popup.warnCol : popup.accent
                  enabled: !popup.runningAction
                  onClicked: popup._handleEjectClick(remCard.modelData.path, remCard.modelData.model)
                }
              }

              // USB 3 -> USB 2 fallback warning banner
              Rectangle {
                visible: Model.isUsbSlow(remCard.modelData)
                width: parent.width
                implicitHeight: slowTxt.implicitHeight + Style.space(8)
                radius: Math.max(2, popup._cardRadius() - 3)
                color: Qt.rgba(popup.warnCol.r, popup.warnCol.g, popup.warnCol.b, 0.12)
                border.width: Style.spacing.hairline
                border.color: Qt.rgba(popup.warnCol.r, popup.warnCol.g, popup.warnCol.b, 0.42)

                PlainText {
                  id: slowTxt
                  anchors.left: parent.left
                  anchors.right: parent.right
                  anchors.verticalCenter: parent.verticalCenter
                  anchors.margins: Style.space(6)
                  wrapMode: Text.WordWrap
                  text: "⚠ " + strings.t("removable.usbSlow").arg(Model.formatUsbSpeed(remCard.modelData.usbSpeedMbps))
                  color: popup.warnCol
                  font.family: Style.font.family
                  font.pixelSize: Math.max(8, Style.font.caption - 2)
                }
              }

              // Partitions list
              Repeater {
                model: Model.toArray(remCard.modelData.partitions)
                delegate: Column {
                  id: partItem
                  required property var modelData
                  width: parent.width
                  spacing: Style.space(3)

                  RowLayout {
                    width: parent.width
                    spacing: Style.space(6)
                    PlainText {
                      text: partItem.modelData.label
                      color: popup.fg
                      font.family: Style.font.family
                      font.pixelSize: Math.max(9, Style.font.caption - 1)
                      font.bold: true
                    }
                    PlainText {
                      visible: Boolean(partItem.modelData.fstype)
                      text: partItem.modelData.fstype
                      color: popup.muted
                      font.family: Style.font.family
                      font.pixelSize: Math.max(8, Style.font.caption - 2)
                    }
                    PlainText {
                      Layout.fillWidth: true
                      elide: Text.ElideRight
                      text: partItem.modelData.mounted
                        ? (partItem.modelData.mountpoint + " · " + Model.formatBytes(partItem.modelData.usedBytes) + " / " + Model.formatBytes(partItem.modelData.totalBytes))
                        : strings.t("removable.unmounted")
                      color: popup.muted
                      font.family: Style.font.family
                      font.pixelSize: Math.max(8, Style.font.caption - 2)
                    }
                    Button {
                      visible: !partItem.modelData.mounted && popup.hasUdisks
                      text: strings.t("action.mount")
                      fontSize: Math.max(8, Style.font.caption - 2)
                      bordered: true
                      horizontalPadding: Style.space(6)
                      verticalPadding: Style.space(1)
                      foreground: popup.accent
                      accent: popup.accent
                      enabled: !popup.runningAction
                      onClicked: popup.mountRequested(partItem.modelData.path, partItem.modelData.label)
                    }
                    Button {
                      visible: Boolean(partItem.modelData.mounted && partItem.modelData.mountpoint && popup.hasTerminal)
                      text: strings.t("action.term")
                      fontSize: Math.max(8, Style.font.caption - 2)
                      bordered: true
                      horizontalPadding: Style.space(6)
                      verticalPadding: Style.space(1)
                      foreground: popup.muted
                      accent: popup.accent
                      onClicked: popup.openTermRequested(partItem.modelData.mountpoint)
                    }
                    Button {
                      visible: Boolean(partItem.modelData.mounted && partItem.modelData.mountpoint)
                      text: strings.t("action.open")
                      fontSize: Math.max(8, Style.font.caption - 2)
                      bordered: true
                      horizontalPadding: Style.space(6)
                      verticalPadding: Style.space(1)
                      foreground: popup.accent
                      accent: popup.accent
                      onClicked: popup.openMountRequested(partItem.modelData.mountpoint)
                    }
                  }

                  Rectangle {
                    visible: Boolean(partItem.modelData.mounted && Number(partItem.modelData.totalBytes) > 0)
                    width: parent.width
                    height: Style.space(4)
                    radius: height / 2
                    color: Qt.rgba(popup.fg.r, popup.fg.g, popup.fg.b, 0.09)
                    Rectangle {
                      width: Math.max(height, parent.width * Math.max(0, Math.min(100, Number(partItem.modelData.usedPct) || 0)) / 100)
                      height: parent.height
                      radius: height / 2
                      color: popup._usageColor(partItem.modelData.usedPct)
                    }
                  }
                }
              }
            }
          }
        }
      }
    }

    // ==================== TAB 2: INTERNAL & TEMPS ====================
    Column {
      visible: popup.activeTab === "internal"
      width: parent.width
      spacing: Style.space(6)

      Rectangle {
        visible: Model.toArray(popup.internalList).length === 0
        width: parent.width
        implicitHeight: Style.space(56)
        radius: popup._cardRadius()
        color: popup.cardBg
        border.width: Style.spacing.hairline
        border.color: popup.cardBorder
        PlainText {
          anchors.centerIn: parent
          text: strings.t("internal.empty")
          color: popup.muted
          font.family: Style.font.family
          font.pixelSize: Style.font.caption
        }
      }

      Column {
        visible: Model.toArray(popup.internalList).length > 0
        width: parent.width
        spacing: Style.space(6)

        Repeater {
          model: Model.toArray(popup.internalList).slice(0, 6)
          delegate: Rectangle {
            id: intCard
            required property var modelData
            readonly property color tCol: popup._tempColor(modelData.tempC)
            width: parent.width
            implicitHeight: intCol.implicitHeight + Style.space(14)
            radius: Math.max(2, popup._cardRadius() - 2)
            color: popup.cardBg
            border.width: Style.spacing.hairline
            border.color: popup.cardBorder

            Column {
              id: intCol
              anchors.left: parent.left
              anchors.right: parent.right
              anchors.verticalCenter: parent.verticalCenter
              anchors.margins: Style.space(8)
              spacing: Style.space(5)

              RowLayout {
                width: parent.width
                spacing: Style.space(6)
                Rectangle {
                  radius: Style.space(3)
                  color: Qt.rgba(popup.fg.r, popup.fg.g, popup.fg.b, 0.08)
                  implicitWidth: itTxt.implicitWidth + Style.space(8)
                  implicitHeight: Style.space(16)
                  PlainText { id: itTxt; anchors.centerIn: parent; text: intCard.modelData.transport; color: popup.muted; font.family: Style.font.family; font.pixelSize: Math.max(8, Style.font.caption - 2); font.bold: true }
                }
                PlainText {
                  Layout.fillWidth: true
                  elide: Text.ElideRight
                  text: intCard.modelData.model + " · " + Model.formatBytes(intCard.modelData.sizeBytes)
                  color: popup.fg
                  font.family: Style.font.family
                  font.pixelSize: Style.font.caption
                  font.bold: true
                }
                PlainText {
                  visible: Boolean(popup._ioLabel(intCard.modelData.kname))
                  text: popup._ioLabel(intCard.modelData.kname)
                  color: popup.accent
                  font.family: Style.font.family
                  font.pixelSize: Math.max(8, Style.font.caption - 2)
                  font.bold: true
                }
                Rectangle {
                  radius: Style.space(3)
                  color: Qt.rgba(intCard.tCol.r, intCard.tCol.g, intCard.tCol.b, 0.16)
                  border.width: Style.spacing.hairline
                  border.color: Qt.rgba(intCard.tCol.r, intCard.tCol.g, intCard.tCol.b, 0.45)
                  implicitWidth: tpTxt.implicitWidth + Style.space(8)
                  implicitHeight: Style.space(18)
                  PlainText {
                    id: tpTxt
                    anchors.centerIn: parent
                    text: Number(intCard.modelData.tempC) >= 0 ? (String(intCard.modelData.tempC) + "°C") : strings.t("internal.noTemp")
                    color: intCard.tCol
                    font.family: Style.font.family
                    font.pixelSize: Math.max(9, Style.font.caption - 1)
                    font.bold: true
                  }
                }
              }

              Repeater {
                model: Model.toArray(intCard.modelData.partitions).filter(function(p) { return p && p.mounted }).slice(0, 3)
                delegate: Column {
                  id: ipRow
                  required property var modelData
                  width: parent.width
                  spacing: Style.space(2)
                  RowLayout {
                    width: parent.width
                    spacing: Style.space(6)
                    PlainText { text: ipRow.modelData.mountpoint; color: popup.fg; font.family: Style.font.family; font.pixelSize: Math.max(9, Style.font.caption - 1); font.bold: true }
                    PlainText { text: ipRow.modelData.fstype; color: popup.muted; font.family: Style.font.family; font.pixelSize: Math.max(8, Style.font.caption - 2) }
                    Item { Layout.fillWidth: true }
                    PlainText {
                      text: Model.formatBytes(ipRow.modelData.usedBytes) + " / " + Model.formatBytes(ipRow.modelData.totalBytes) + " (" + ipRow.modelData.usedPct + "%)"
                      color: popup.muted
                      font.family: Style.font.family
                      font.pixelSize: Math.max(8, Style.font.caption - 2)
                    }
                  }
                  Rectangle {
                    width: parent.width
                    height: Style.space(4)
                    radius: height / 2
                    color: Qt.rgba(popup.fg.r, popup.fg.g, popup.fg.b, 0.09)
                    Rectangle {
                      width: Math.max(height, parent.width * Math.max(0, Math.min(100, Number(ipRow.modelData.usedPct) || 0)) / 100)
                      height: parent.height
                      radius: height / 2
                      color: popup._usageColor(ipRow.modelData.usedPct)
                    }
                  }
                }
              }
            }
          }
        }
      }
    }

    // ==================== TAB 3: NETWORK MOUNTS ====================
    Column {
      visible: popup.activeTab === "network"
      width: parent.width
      spacing: Style.space(5)

      Rectangle {
        visible: Model.toArray(popup.networkList).length === 0
        width: parent.width
        implicitHeight: Style.space(62)
        radius: popup._cardRadius()
        color: popup.cardBg
        border.width: Style.spacing.hairline
        border.color: popup.cardBorder
        PlainText {
          anchors.centerIn: parent
          text: strings.t("network.empty")
          color: popup.muted
          font.family: Style.font.family
          font.pixelSize: Style.font.caption
        }
      }

      Column {
        visible: Model.toArray(popup.networkList).length > 0
        width: parent.width
        spacing: Style.space(5)

        Repeater {
          model: Model.toArray(popup.networkList).slice(0, 10)
          delegate: Rectangle {
            id: nmRow
            required property var modelData
            width: parent.width
            height: Style.space(40)
            radius: Math.max(2, popup._cardRadius() - 2)
            color: popup.cardBg
            border.width: Style.spacing.hairline
            border.color: popup.cardBorder

            RowLayout {
              anchors.fill: parent
              anchors.leftMargin: Style.space(8)
              anchors.rightMargin: Style.space(8)
              spacing: Style.space(7)

              Rectangle {
                radius: Style.space(3)
                color: Qt.rgba(popup.accent.r, popup.accent.g, popup.accent.b, 0.16)
                implicitWidth: npTxt.implicitWidth + Style.space(8)
                implicitHeight: Style.space(16)
                PlainText { id: npTxt; anchors.centerIn: parent; text: nmRow.modelData.protocol; color: popup.accent; font.family: Style.font.family; font.pixelSize: Math.max(8, Style.font.caption - 2); font.bold: true }
              }

              Column {
                Layout.fillWidth: true
                spacing: 0
                PlainText { width: parent.width; elide: Text.ElideRight; text: nmRow.modelData.mountpoint; color: popup.fg; font.family: Style.font.family; font.pixelSize: Style.font.caption; font.bold: true }
                PlainText { width: parent.width; elide: Text.ElideRight; text: nmRow.modelData.source; color: popup.muted; font.family: Style.font.family; font.pixelSize: Math.max(8, Style.font.caption - 2) }
              }

              Button {
                visible: popup.hasTerminal
                text: strings.t("action.term")
                fontSize: Math.max(9, Style.font.caption - 1)
                bordered: true
                horizontalPadding: Style.space(7)
                verticalPadding: Style.space(1)
                foreground: popup.muted
                accent: popup.accent
                onClicked: popup.openTermRequested(nmRow.modelData.mountpoint)
              }

              Button {
                text: strings.t("action.open")
                fontSize: Math.max(9, Style.font.caption - 1)
                bordered: true
                horizontalPadding: Style.space(7)
                verticalPadding: Style.space(1)
                foreground: popup.accent
                accent: popup.accent
                onClicked: popup.openMountRequested(nmRow.modelData.mountpoint)
              }
            }
          }
        }
      }
    }
  }
}
