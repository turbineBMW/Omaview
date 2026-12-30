import Quickshell
import Quickshell.Wayland
import Quickshell.Widgets
import QtQuick
import QtQuick.Effects
import qs.Commons

// One workspace drawn to scale: the monitor as a wallpaper rectangle, always
// centered, with each window at its real position. In the scrolling layout,
// columns that sit outside the monitor spill past the wallpaper on either
// side; where they run past the view's edge they fade out. With clipToMonitor
// the view is just the monitor rectangle (used for the workspace strip).
Item {
  id: view

  property int wsId: 0
  property string wsName: ""
  property var clients: []
  property real monW: 1920
  property real monH: 1080
  property real s: 0.25
  property string wallpaper: ""
  property bool clipToMonitor: false
  property bool live: true
  property bool isActive: false
  property bool showBadges: true
  property real radius: 0
  property int animationDuration: 140
  property int animationEasing: Easing.OutCubic
  // Resolves a Hyprland address to the Wayland toplevel to capture, and a
  // window class to an icon URL. Both are supplied by Omaview.qml.
  property var toplevelFor: null
  property var iconFor: null

  signal previewReady()
  signal windowActivated(string address)
  signal windowAccepted(string address)
  signal windowCloseRequested(string address)
  signal workspaceActivated(int wsId)

  readonly property real wallW: monW * s
  readonly property real wallH: monH * s
  readonly property real fadeW: Style.space(90)
  readonly property real originX: clipToMonitor ? 0 : (width - wallW) / 2
  // The parent clips the workspace stack to the overview viewport. Capture
  // only windows intersecting its visible area, including during a slide.
  readonly property real captureTop: Math.max(0, -y)
  readonly property real captureBottom: Math.min(height, parent ? parent.height - y : height)

  function previewStatus() {
    var result = []
    for (var i = 0; i < windowPreviews.count; i++) {
      var preview = windowPreviews.itemAt(i)
      if (!preview) continue
      var position = preview.mapToItem(null, 0, 0)
      result.push({ address: preview.address, capturing: preview.previewActive,
                    hasContent: preview.hasPreview, x: position.x, y: position.y,
                    w: preview.width, h: preview.height, radius: preview.radius, border: preview.border.width })
    }
    return result
  }

  function wallpaperStatus() {
    var position = wall.mapToItem(null, 0, 0)
    return { workspace: view.wsId, x: position.x, y: position.y,
             w: wall.width, h: wall.height, radius: wall.radius, scale: view.s }
  }

  // Whether any window runs past the left / right edge of the view.
  readonly property bool overflowLeft: {
    if (clipToMonitor) return false
    for (var i = 0; i < clients.length; i++) if (originX + clients[i].x * s < 0) return true
    return false
  }
  readonly property bool overflowRight: {
    if (clipToMonitor) return false
    for (var i = 0; i < clients.length; i++) if (originX + (clients[i].x + clients[i].w) * s > width) return true
    return false
  }

  // The nearest tiled window lying past the monitor's left / right edge. In
  // the scrolling layout, focusing it scrolls the layout one step that way.
  function offscreenNeighbor(side) {
    var best = null
    for (var i = 0; i < clients.length; i++) {
      var c = clients[i]
      if (c.floating === true) continue
      if (side < 0 ? c.x >= 0 : c.x + c.w <= monW) continue
      if (!best || (side < 0 ? c.x + c.w > best.x + best.w : c.x < best.x)) best = c
    }
    return best ? best.address : ""
  }
  readonly property bool scrollChips: !clipToMonitor && isActive
  readonly property string offscreenLeft: scrollChips ? offscreenNeighbor(-1) : ""
  readonly property string offscreenRight: scrollChips ? offscreenNeighbor(1) : ""

  height: wallH
  clip: true

  // Windows live in a ListModel keyed by address so a refresh updates the
  // existing previews in place: geometry animates and captures keep running
  // instead of every delegate being rebuilt.
  ListModel { id: windows }

  // Compact geometry events retain the other client objects by identity.
  // Keep a stable address index and only touch rows whose data changed.
  property var previousClients: ({})
  property var indices: ({})
  property double lastMotionAt: 0
  property int motionDuration: animationDuration

  function syncWindows() {
    var next = ({})
    var moved = false
    for (var i = 0; i < clients.length; i++) {
      var c = clients[i]
      next[c.address] = c
      var prev = previousClients[c.address]
      if (prev === c) continue
      if (!moved && prev && (prev.x !== c.x || prev.y !== c.y || prev.w !== c.w || prev.h !== c.h)) {
        // A resize or drag can send a new target every frame. Follow those
        // changes closely instead of trailing each one by the full animation.
        var now = Date.now()
        motionDuration = now - lastMotionAt < 50 ? Math.min(32, animationDuration) : animationDuration
        lastMotionAt = now
        moved = true
      }
      var row = { address: c.address, cx: c.x, cy: c.y, cw: c.w, ch: c.h, cls: c.cls,
                  title: c.title, floating: c.floating === true, focused: c.focused === true }
      var at = indices[c.address]
      if (at !== undefined) windows.set(at, row)
      else {
        indices[c.address] = windows.count
        windows.append(row)
      }
    }
    if (windows.count > clients.length) {
      for (var k = windows.count - 1; k >= 0; k--) if (!next[windows.get(k).address]) windows.remove(k)
      indices = ({})
      for (var j = 0; j < windows.count; j++) indices[windows.get(j).address] = j
    }
    previousClients = next
  }
  onClientsChanged: syncWindows()
  Component.onCompleted: syncWindows()

  Item {
    id: edgeMask
    anchors.fill: parent
    visible: false
    layer.enabled: flick.layer.enabled

    Rectangle {
      anchors.fill: parent
      radius: view.clipToMonitor ? view.radius : 0
      gradient: Gradient {
        orientation: Gradient.Horizontal
        GradientStop { position: 0.0; color: view.overflowLeft ? "transparent" : "black" }
        GradientStop { position: Math.min(0.49, view.fadeW / Math.max(1, view.width)); color: "black" }
        GradientStop { position: 1 - Math.min(0.49, view.fadeW / Math.max(1, view.width)); color: "black" }
        GradientStop { position: 1.0; color: view.overflowRight ? "transparent" : "black" }
      }
    }
  }

  Item {
    id: flick
    visible: view.captureBottom > view.captureTop
    anchors.fill: parent

    // The mask is a sibling of this layer: a mask inside the item it masks
    // never renders.
    layer.enabled: view.overflowLeft || view.overflowRight || (view.clipToMonitor && view.radius > 0)
    layer.effect: MultiEffect {
      maskEnabled: true
      maskSource: edgeMask
      // Without a spread the mask is a hard alpha threshold, not a gradient.
      maskThresholdMin: 0.5
      maskSpreadAtMin: 1.0
    }

    ClippingRectangle {
      id: wall
      x: view.originX
      y: 0
      width: view.wallW
      height: view.wallH
      radius: view.radius
      color: Color.background

      Image {
        anchors.fill: parent
        source: view.wallpaper
        fillMode: Image.PreserveAspectCrop
        asynchronous: true
        cache: true
        sourceSize.width: Math.round(view.wallW * Screen.devicePixelRatio)
      }

      MouseArea {
        anchors.fill: parent
        onClicked: view.workspaceActivated(view.wsId)
      }
    }

    Repeater {
      id: windowPreviews
      model: windows

      delegate: ClippingRectangle {
        id: win
        required property string address
        required property real cx
        required property real cy
        required property real cw
        required property real ch
        required property string cls
        required property string title
        required property bool floating
        required property bool focused
        readonly property var toplevel: view.toplevelFor ? view.toplevelFor(address) : null
        // Skip clipping and compositing completely offscreen windows too.
        visible: x + width > 0 && x < view.width
          && y + height > view.captureTop && y < view.captureBottom
        readonly property bool previewActive: view.live && visible
        readonly property bool hasPreview: capture.hasContent
        onHasPreviewChanged: if (hasPreview) view.previewReady()

        x: view.originX + cx * view.s
        y: cy * view.s
        width: Math.max(4, cw * view.s)
        height: Math.max(4, ch * view.s)
        z: floating ? 2 : (focused ? 1 : 0)
        radius: view.radius
        color: Color.background
        // Keep the capture at the real window's full size when the focus
        // border appears; clip its pixels and border to the same curve.
        contentInsideBorder: false
        border.width: (win.focused && view.isActive) || hover.containsMouse ? Math.max(1, Style.space(2)) : 0
        border.color: Color.accent

        Behavior on x { enabled: view.live; NumberAnimation { duration: view.motionDuration; easing.type: view.animationEasing } }
        Behavior on y { enabled: view.live; NumberAnimation { duration: view.motionDuration; easing.type: view.animationEasing } }
        Behavior on width { enabled: view.live; NumberAnimation { duration: view.motionDuration; easing.type: view.animationEasing } }
        Behavior on height { enabled: view.live; NumberAnimation { duration: view.motionDuration; easing.type: view.animationEasing } }

        ScreencopyView {
          id: capture
          anchors.fill: parent
          captureSource: win.previewActive ? win.toplevel : null
          live: win.previewActive
          paintCursor: false
        }

        Rectangle {
          anchors.fill: parent
          color: hover.containsMouse ? Util.alpha(Color.accent, 0.10) : "transparent"
        }

        Image {
          visible: view.showBadges
          width: Math.min(Style.space(34), win.height * 0.4)
          height: width
          anchors.horizontalCenter: parent.horizontalCenter
          anchors.bottom: parent.bottom
          anchors.bottomMargin: Style.space(4)
          source: view.showBadges && view.iconFor ? view.iconFor(win.cls) : ""
          // Same decode size as the dock and grid, so all share one cached image.
          sourceSize.width: 128
          sourceSize.height: 128
          asynchronous: true
        }

        Rectangle {
          visible: view.showBadges && hover.containsMouse
          anchors.top: parent.top
          anchors.horizontalCenter: parent.horizontalCenter
          anchors.topMargin: Style.space(4)
          width: Math.min(parent.width - Style.space(8), titleText.implicitWidth + Style.space(12))
          height: titleText.implicitHeight + Style.space(6)
          radius: height / 2
          color: Util.alpha(Color.background, 0.85)

          Text {
            id: titleText
            anchors.centerIn: parent
            width: parent.width - Style.space(12)
            horizontalAlignment: Text.AlignHCenter
            elide: Text.ElideRight
            text: win.title
            color: Color.foreground
            font.family: Style.font.family
            font.pixelSize: Style.font.caption
          }
        }

        MouseArea {
          id: hover
          anchors.fill: parent
          hoverEnabled: true
          acceptedButtons: Qt.LeftButton | Qt.MiddleButton
          onClicked: function(mouse) {
            if (mouse.button === Qt.MiddleButton) view.windowCloseRequested(win.address)
            else view.windowAccepted(win.address)
          }
        }

        // Always there on the workspace in front: a finger can't hover, and
        // has no middle button.
        Rectangle {
          visible: view.isActive && win.width >= Style.space(140) && win.height >= Style.space(100)
          anchors.top: parent.top
          anchors.right: parent.right
          anchors.margins: Style.space(8)
          width: Style.space(40)
          height: width
          radius: width / 2
          color: closeArea.pressed || closeArea.containsMouse ? Color.accent : Util.alpha(Color.background, 0.8)
          border.width: 1
          border.color: Util.alpha(Color.foreground, 0.25)

          Text {
            anchors.centerIn: parent
            textFormat: Text.PlainText
            text: "\u{F0156}"
            color: closeArea.pressed || closeArea.containsMouse ? Color.background : Color.foreground
            font.family: Style.font.family
            font.pixelSize: Style.font.heading
          }

          MouseArea {
            id: closeArea
            anchors.fill: parent
            anchors.margins: -Style.space(6)
            hoverEnabled: true
            onClicked: view.windowCloseRequested(win.address)
          }
        }
      }
    }

    Rectangle {
      x: view.originX + Style.space(6)
      y: Style.space(6)
      z: 3 // Above both focused (1) and floating (2) window previews.
      visible: view.showBadges
      width: Math.max(height, wsLabel.implicitWidth + Style.space(10))
      height: wsLabel.implicitHeight + Style.space(4)
      radius: height / 2
      color: Util.alpha(Color.background, 0.8)

      Text {
        id: wsLabel
        anchors.centerIn: parent
        text: view.wsName
        color: view.isActive ? Color.accent : Color.foreground
        font.family: Style.font.family
        font.pixelSize: Style.font.caption
      }
    }
  }

  // Circle chips that scroll an overflowing scrolling layout. They sit on the
  // wallpaper's edges, outside the masked layer so they never fade.
  Repeater {
    model: [-1, 1]

    delegate: Rectangle {
      id: chip
      required property int modelData
      readonly property string target: modelData < 0 ? view.offscreenLeft : view.offscreenRight
      visible: target !== ""
      z: 4
      width: Style.space(48)
      height: width
      radius: width / 2
      x: modelData < 0 ? view.originX + Style.space(8) : view.originX + view.wallW - width - Style.space(8)
      anchors.verticalCenter: parent.verticalCenter
      color: chipArea.containsMouse ? Util.alpha(Color.accent, 0.9) : Util.alpha(Color.background, 0.85)
      border.width: Math.max(1, Style.space(1))
      border.color: Util.alpha(Color.accent, chipArea.containsMouse ? 1 : 0.5)

      Text {
        anchors.centerIn: parent
        anchors.verticalCenterOffset: -Style.space(2)
        text: chip.modelData < 0 ? "‹" : "›"
        color: chipArea.containsMouse ? Color.background : Color.foreground
        font.family: Style.font.family
        font.pixelSize: Style.space(32)
      }

      MouseArea {
        id: chipArea
        anchors.fill: parent
        hoverEnabled: true
        cursorShape: Qt.PointingHandCursor
        onClicked: view.windowActivated(chip.target)
      }
    }
  }

  Rectangle {
    visible: view.clipToMonitor
    anchors.fill: parent
    color: "transparent"
    radius: view.radius
    border.width: view.isActive ? Math.max(1, Style.space(2)) : 0
    border.color: Color.accent
  }
}
