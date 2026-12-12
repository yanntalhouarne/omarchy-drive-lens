import QtQuick

// Crisp monochrome/status-tinted removable drive & eject icon rendered via Canvas.
Item {
  id: root
  property color iconColor: "#e8edf6"
  property real strokeRatio: 0.095

  implicitWidth: 16
  implicitHeight: 16

  onIconColorChanged: canvas.requestPaint()
  onWidthChanged: canvas.requestPaint()
  onHeightChanged: canvas.requestPaint()

  Canvas {
    id: canvas
    anchors.fill: parent
    antialiasing: true
    renderTarget: Canvas.FramebufferObject

    onPaint: {
      var ctx = getContext("2d")
      ctx.reset()
      var w = width
      var h = height
      if (w <= 0 || h <= 0) return

      var s = Math.min(w, h)
      var ox = (w - s) * 0.5
      var oy = (h - s) * 0.5
      var lw = Math.max(1.25, s * root.strokeRatio)

      ctx.strokeStyle = root.iconColor
      ctx.fillStyle = root.iconColor
      ctx.lineWidth = lw
      ctx.lineCap = "round"
      ctx.lineJoin = "round"

      // Top eject triangle (filled cleanly)
      ctx.beginPath()
      ctx.moveTo(ox + s * 0.50, oy + s * 0.14)
      ctx.lineTo(ox + s * 0.78, oy + s * 0.48)
      ctx.lineTo(ox + s * 0.22, oy + s * 0.48)
      ctx.closePath()
      ctx.stroke()

      // Bottom drive bar / tray
      var x = ox + s * 0.16
      var y = oy + s * 0.62
      var rw = s * 0.68
      var rh = s * 0.24
      var r = s * 0.07
      ctx.beginPath()
      ctx.moveTo(x + r, y)
      ctx.lineTo(x + rw - r, y)
      ctx.quadraticCurveTo(x + rw, y, x + rw, y + r)
      ctx.lineTo(x + rw, y + rh - r)
      ctx.quadraticCurveTo(x + rw, y + rh, x + rw - r, y + rh)
      ctx.lineTo(x + r, y + rh)
      ctx.quadraticCurveTo(x, y + rh, x, y + rh - r)
      ctx.lineTo(x, y + r)
      ctx.quadraticCurveTo(x, y, x + r, y)
      ctx.closePath()
      ctx.stroke()

      // Activity LED dot on right side of drive tray
      ctx.beginPath()
      ctx.arc(x + rw * 0.80, y + rh * 0.50, Math.max(0.95, s * 0.055), 0, Math.PI * 2)
      ctx.fill()
    }
  }
}
