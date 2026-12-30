import Quickshell
import QtQuick
import qs.Commons

// The dock strip: pinned apps, then anything else that is running, with hover
// tooltips, running-window dots, Ctrl letter hints and drag-to-reorder for the
// pinned section. Omaview shows one at full size inside the overview and, when
// enabled, a scaled copy on the desktop. Items are supplied by Omaview.qml:
//   [{ key, appId, name, icon, pinned, windows: [{ address, focused, focusOrder }], sepBefore }]
Rectangle {
  id: dock

  property var items: []
  property var pinnedOrder: []
  property string position: "bottom"
  readonly property bool vertical: position === "left" || position === "right"
  property real maxWidth: 1e9
  property real maxHeight: 1e9
  property int iconSize: Style.space(44)
  property real spacing: Style.space(6)
  property real padding: Style.space(10)
  property bool hintsVisible: false
  property var shortcutKeys: []
  property var launchingKeys: ({})
  property var iconSource: null
  property color backgroundColor: Color.bar.background
  property real backgroundOpacity: 0.85
  property bool borderVisible: true
  property color borderColor: Util.alpha(Color.foreground, 0.18)

  signal activated(var item, bool forceNew)
  // Points are in window coordinates, so the caller can place a menu.
  signal contextRequested(var item, point at)
  signal backgroundContextRequested(point at)
  signal reordered(var appIds)
  signal scrolled(int steps)

  // Slots are keyed by item key and updated in place, so a window opening,
  // closing or changing focus never rebuilds an icon. They also freeze during
  // a pointer press so a changing list cannot destroy the MouseArea that owns
  // the grab.
  property var displayItems: []
  readonly property var itemsByKey: {
    var byKey = ({})
    for (var i = 0; i < displayItems.length; i++) byKey[displayItems[i].key] = displayItems[i]
    return byKey
  }
  readonly property var emptyItem: ({ key: "", appId: "", name: "", icon: "", pinned: false, windows: [], sepBefore: false })
  property var pressedItem: null
  property bool dragging: false
  property bool dragCanceled: false
  property point dragPoint: Qt.point(0, 0)
  property bool dropValid: false
  property string dropBefore: ""
  property real dropPos: 0
  property real wheelAccumulator: 0

  ListModel { id: slots }

  function syncItems() {
    if (dock.pressedItem) return
    dock.displayItems = dock.items
    var keys = dock.items.map(function(item) { return item.key })
    for (var i = 0; i < keys.length; i++) {
      if (i < slots.count && slots.get(i).key === keys[i]) continue
      var found = -1
      for (var j = i + 1; j < slots.count; j++) if (slots.get(j).key === keys[i]) { found = j; break }
      if (found >= 0) slots.move(found, i, 1)
      else slots.insert(i, { key: keys[i] })
    }
    if (slots.count > keys.length) slots.remove(keys.length, slots.count - keys.length)
  }
  onItemsChanged: syncItems()
  Component.onCompleted: syncItems()

  function letterFor(key) {
    var index = dock.shortcutKeys.indexOf(key)
    return index >= 0 ? String.fromCharCode(97 + index) : ""
  }

  function clearDrag() {
    dock.dragging = false
    dock.dragCanceled = false
    dock.dropValid = false
    dock.pressedItem = null
    dock.syncItems()
  }

  function cancelDrag() {
    dock.dragCanceled = true
    dock.dragging = false
    dock.dropValid = false
  }

  function slotGeometry() {
    var result = []
    for (var i = 0; i < dockIcons.count; i++) {
      var slot = dockIcons.itemAt(i)
      if (!slot) continue
      var point = slot.mapToItem(null, 0, 0)
      result.push({ key: slot.item.key, pinned: slot.item.pinned,
                    x: point.x, y: point.y, w: slot.width * dock.scale, h: slot.height * dock.scale })
    }
    return result
  }

  function tooltipGeometry() {
    for (var i = 0; i < dockIcons.count; i++) {
      var slot = dockIcons.itemAt(i)
      if (!slot || !slot.tooltip || !slot.tooltip.visible) continue
      var topLeft = slot.tooltip.mapToItem(null, 0, 0)
      var bottomRight = slot.tooltip.mapToItem(null, slot.tooltip.width, slot.tooltip.height)
      return { key: slot.item.key, text: slot.item.name,
               x: topLeft.x, y: topLeft.y,
               w: bottomRight.x - topLeft.x, h: bottomRight.y - topLeft.y,
               fontSize: slot.tooltip.fontSize }
    }
    return null
  }

  function updateDrag(point) {
    if (!dock.pressedItem || dock.dragCanceled) return
    dock.dragging = true
    dock.dragPoint = point
    dock.dropValid = false
    dock.dropBefore = ""
    var firstEdge = 0, lastEdge = 0, found = false, targetFound = false
    var along = dock.vertical ? point.y : point.x
    var across = dock.vertical ? point.x : point.y
    var acrossLimit = dock.vertical ? dock.width : dock.height
    for (var i = 0; i < dockIcons.count; i++) {
      var slot = dockIcons.itemAt(i)
      if (!slot || !slot.item.pinned) continue
      var position = slot.mapToItem(dock, 0, 0)
      var start = dock.vertical ? position.y : position.x
      var extent = dock.vertical ? slot.height : slot.width
      if (!found) { firstEdge = start; found = true }
      lastEdge = start + extent
      if (!targetFound && slot.item.key !== dock.pressedItem.key && along < start + extent / 2) {
        dock.dropBefore = slot.item.appId
        dock.dropPos = start - dockGrid.spacing / 2
        targetFound = true
      }
    }
    if (!targetFound) dock.dropPos = lastEdge + dockGrid.spacing / 2
    var margin = Style.space(8)
    dock.dropValid = found && along >= firstEdge - margin && along <= lastEdge + margin
      && across >= -margin && across <= acrossLimit + margin
  }

  function finishDrag() {
    if (dock.dragging && dock.dropValid && !dock.dragCanceled && dock.pressedItem) {
      var next = dock.pinnedOrder.slice()
      var from = next.indexOf(dock.pressedItem.appId)
      if (from >= 0) {
        next.splice(from, 1)
        var to = dock.dropBefore ? next.indexOf(dock.dropBefore) : next.length
        if (to >= 0) {
          next.splice(to, 0, dock.pressedItem.appId)
          if (JSON.stringify(next) !== JSON.stringify(dock.pinnedOrder)) dock.reordered(next)
        }
      }
    }
    // MouseArea emits clicked after released. Keep the drag flag and frozen
    // slots until that event finishes so a drop cannot launch the app.
    Qt.callLater(dock.clearDrag)
  }

  readonly property int separatorCount: {
    var count = 0
    for (var i = 0; i < displayItems.length; i++) if (displayItems[i].sepBefore) count++
    return count
  }
  readonly property real cellPadAlong: Style.space(8)
  readonly property real cellPadAcross: Style.space(10)
  readonly property real fixedAlong: separatorCount
  readonly property real scalableAlong: displayItems.length > 0
    ? displayItems.length * (iconSize + cellPadAlong)
      + (Math.max(0, displayItems.length - 1) + separatorCount) * spacing
      + padding * 2
    : 0
  readonly property real naturalAlong: scalableAlong + fixedAlong
  readonly property real maxAlong: vertical ? maxHeight : maxWidth
  readonly property real fitScale: maxAlong > 0 && naturalAlong > maxAlong
    ? Math.max(0.05, Math.min(1, (maxAlong - fixedAlong) / Math.max(1, scalableAlong)))
    : 1
  readonly property real effectiveIconSize: iconSize * fitScale
  readonly property real effectiveSpacing: spacing * fitScale
  readonly property real effectivePadding: padding * fitScale
  readonly property real effectiveCellPadAlong: cellPadAlong * fitScale
  readonly property real effectiveCellPadAcross: cellPadAcross * fitScale

  // The cross-axis gets less padding than the ends; the running dots already
  // sit along the screen-edge side of each icon's cell.
  width: vertical
    ? effectiveIconSize + effectiveCellPadAcross + effectivePadding * 1.2
    : (maxWidth > 0 ? Math.min(maxWidth, dockGrid.implicitWidth + effectivePadding * 2) : dockGrid.implicitWidth + effectivePadding * 2)
  height: vertical
    ? (maxHeight > 0 ? Math.min(maxHeight, dockGrid.implicitHeight + effectivePadding * 2) : dockGrid.implicitHeight + effectivePadding * 2)
    : effectiveIconSize + effectiveCellPadAcross + effectivePadding * 1.2
  radius: Math.max(Style.cornerRadius, Style.space(12)) * fitScale
  color: Util.alpha(backgroundColor, backgroundOpacity)
  border.width: borderVisible ? 1 : 0
  border.color: borderColor
  visible: displayItems.length > 0

  MouseArea {
    anchors.fill: parent
    acceptedButtons: Qt.LeftButton | Qt.RightButton | Qt.MiddleButton
    onClicked: function(mouse) {
      if (mouse.button === Qt.RightButton) dock.backgroundContextRequested(mapToItem(null, mouse.x, mouse.y))
    }
    // Holding a finger down is a touchscreen's right click.
    onPressAndHold: function(mouse) {
      mouse.accepted = mouse.source !== Qt.MouseEventNotSynthesized
      if (mouse.accepted) dock.backgroundContextRequested(mapToItem(null, mouse.x, mouse.y))
    }
    onWheel: function(event) {
      event.accepted = true
      if (event.phase === Qt.ScrollMomentum) return
      var wheel = Util.wheelSteps(dock.wheelAccumulator, event.angleDelta.y)
      dock.wheelAccumulator = wheel.remainder
      if (wheel.steps !== 0) dock.scrolled(wheel.steps)
    }
  }

  Grid {
    id: dockGrid
    anchors.centerIn: parent
    columns: dock.vertical ? 1 : Math.max(1, dockIcons.count)
    spacing: dock.effectiveSpacing

    Repeater {
      id: dockIcons
      model: slots

      delegate: Grid {
        id: dockSlot
        required property string key
        readonly property var item: dock.itemsByKey[key] || dock.emptyItem
        readonly property string shortcutLetter: dock.letterFor(key)
        readonly property alias tooltip: dockTooltip
        z: dockMouse.containsMouse ? 5 : 0
        columns: dock.vertical || !dockSlot.item.sepBefore ? 1 : 2
        spacing: dockSlot.item.sepBefore ? dock.effectiveSpacing : 0

        Item {
          visible: dockSlot.item.sepBefore
          width: dock.vertical ? dockItem.width : 1
          height: dock.vertical ? 1 : dockItem.height

          Rectangle {
            anchors.centerIn: parent
            width: dock.vertical ? dock.effectiveIconSize * 0.7 : 1
            height: dock.vertical ? 1 : dock.effectiveIconSize * 0.7
            color: Util.alpha(Color.foreground, 0.25)
          }
        }

        Item {
          id: dockItem
          readonly property bool launching: !!dock.launchingKeys[dockSlot.key]
          property real pulse: 1
          width: dock.vertical ? dock.effectiveIconSize + dock.effectiveCellPadAcross : dock.effectiveIconSize + dock.effectiveCellPadAlong
          height: dock.vertical ? dock.effectiveIconSize + dock.effectiveCellPadAlong : dock.effectiveIconSize + dock.effectiveCellPadAcross
          opacity: dock.dragging && dock.pressedItem && dock.pressedItem.key === dockSlot.key ? 0.3 : 1

          SequentialAnimation {
            running: dockItem.launching && !Style.reduceMotion
            loops: Animation.Infinite
            onRunningChanged: if (!running) dockItem.pulse = 1
            NumberAnimation { target: dockItem; property: "pulse"; from: 1; to: 0.65; duration: Style.duration(500); easing.type: Easing.InOutSine }
            NumberAnimation { target: dockItem; property: "pulse"; to: 1; duration: Style.duration(500); easing.type: Easing.InOutSine }
          }

          Rectangle {
            anchors.fill: parent
            radius: Style.space(10) * dock.fitScale
            color: dockMouse.containsMouse ? Color.menu.selectedBackground : "transparent"
          }

          Image {
            id: dockImage
            width: dock.effectiveIconSize
            height: dock.effectiveIconSize
            x: dock.position === "left" ? (dockMouse.containsMouse ? Style.space(10) * dock.fitScale : Style.space(8) * dock.fitScale)
              : dock.position === "right" ? (dockMouse.containsMouse ? 0 : Style.space(2) * dock.fitScale)
              : (parent.width - width) / 2
            y: dock.position === "top" ? (dockMouse.containsMouse ? Style.space(10) * dock.fitScale : Style.space(8) * dock.fitScale)
              : dock.position === "bottom" ? (dockMouse.containsMouse ? 0 : Style.space(2) * dock.fitScale)
              : (parent.height - height) / 2
            scale: dockMouse.containsMouse ? 1.12 : 1.0
            opacity: dockItem.launching ? dockItem.pulse : 1
            source: dock.iconSource ? dock.iconSource(dockSlot.item.icon) : ""
            sourceSize.width: 128
            sourceSize.height: 128
            asynchronous: true
            Behavior on scale { NumberAnimation { duration: Style.duration(90); easing.type: Easing.OutCubic } }
            Behavior on x { NumberAnimation { duration: Style.duration(90); easing.type: Easing.OutCubic } }
            Behavior on y { NumberAnimation { duration: Style.duration(90); easing.type: Easing.OutCubic } }
          }

          Grid {
            columns: dock.vertical ? 1 : 3
            spacing: Math.max(1, Style.space(3) * dock.fitScale)
            x: dock.position === "left" ? 0
              : dock.position === "right" ? parent.width - width
              : (parent.width - width) / 2
            y: dock.position === "top" ? 0
              : dock.position === "bottom" ? parent.height - height
              : (parent.height - height) / 2
            Repeater {
              model: Math.min(3, dockSlot.item.windows.length)
              delegate: Rectangle {
                required property int index
                width: dock.vertical ? Math.max(2, Style.space(4) * dock.fitScale) : (index === 0 ? Math.max(4, Style.space(10) * dock.fitScale) : Math.max(2, Style.space(4) * dock.fitScale))
                height: dock.vertical ? (index === 0 ? Math.max(4, Style.space(10) * dock.fitScale) : Math.max(2, Style.space(4) * dock.fitScale)) : Math.max(2, Style.space(4) * dock.fitScale)
                radius: Math.min(width, height) / 2
                color: Color.accent
              }
            }
          }

          Rectangle {
            visible: dock.hintsVisible && dockSlot.shortcutLetter !== ""
            anchors.top: dockImage.top
            anchors.right: dockImage.right
            anchors.topMargin: -Style.space(3) * dock.fitScale
            anchors.rightMargin: -Style.space(3) * dock.fitScale
            width: Math.max(Style.space(14), Style.space(20) * dock.fitScale)
            height: width
            radius: Style.space(6) * dock.fitScale
            color: Color.accent
            border.width: Math.max(1, Style.space(1))
            border.color: Color.background

            Text {
              anchors.centerIn: parent
              textFormat: Text.PlainText
              text: dockSlot.shortcutLetter
              color: Color.background
              font.family: Style.font.family
              font.pixelSize: Math.max(9, Math.round(Style.font.caption * dock.fitScale))
              font.bold: true
            }
          }

          Rectangle {
            id: dockTooltip
            // Counter-scale against dock.scale so desktop hover labels stay at a
            // normal readable size regardless of how small or large the dock is.
            readonly property real invScale: 1 / Math.max(0.01, dock.scale)
            readonly property real edgeOffset: dock.effectivePadding * 0.6 + Style.space(8) * invScale
            readonly property int fontSize: tipText.font.pixelSize
            visible: dockMouse.containsMouse && !dock.dragging && dockSlot.item.name !== ""
            scale: invScale
            transformOrigin: dock.position === "left" ? Item.Left
              : dock.position === "right" ? Item.Right
              : dock.position === "top" ? Item.Top
              : Item.Bottom
            x: dock.position === "left" ? parent.width + edgeOffset
              : dock.position === "right" ? -width - edgeOffset
              : (parent.width - width) / 2
            y: dock.position === "top" ? parent.height + edgeOffset
              : dock.position === "bottom" ? -height - edgeOffset
              : (parent.height - height) / 2
            width: tipText.implicitWidth + Style.space(16)
            height: tipText.implicitHeight + Style.space(8)
            radius: height / 2
            color: Color.tooltip.background
            border.width: 1
            border.color: Util.alpha(Color.tooltip.border, 0.4)

            Text {
              id: tipText
              anchors.centerIn: parent
              textFormat: Text.PlainText
              text: dockSlot.item.name
              color: Color.tooltip.text
              font.family: Style.font.family
              font.pixelSize: Style.font.body
            }
          }

          MouseArea {
            id: dockMouse
            anchors.fill: parent
            hoverEnabled: true
            acceptedButtons: Qt.LeftButton | Qt.MiddleButton | Qt.RightButton
            preventStealing: true
            cursorShape: dock.dragging ? Qt.ClosedHandCursor : Qt.PointingHandCursor
            property point pressPoint: Qt.point(0, 0)

            onPressed: function(mouse) {
              pressPoint = Qt.point(mouse.x, mouse.y)
              if (mouse.button === Qt.LeftButton && dockSlot.item.pinned) {
                dock.pressedItem = dockSlot.item
                dock.dragCanceled = false
              }
            }
            onPositionChanged: function(mouse) {
              if (!(mouse.buttons & Qt.LeftButton) || !dock.pressedItem
                  || dock.pressedItem.key !== dockSlot.key || dock.dragCanceled) return
              var dx = mouse.x - pressPoint.x, dy = mouse.y - pressPoint.y
              if (!dock.dragging && dx * dx + dy * dy < drag.threshold * drag.threshold) return
              dock.updateDrag(mapToItem(dock, mouse.x, mouse.y))
            }
            onPressAndHold: function(mouse) {
              mouse.accepted = mouse.source !== Qt.MouseEventNotSynthesized && !dock.dragging
              if (!mouse.accepted) return
              // The menu takes over: this press no longer drags or launches.
              dock.cancelDrag()
              dock.contextRequested(dockSlot.item, mapToItem(null, mouse.x, mouse.y))
            }
            onReleased: function(mouse) {
              if (mouse.button === Qt.LeftButton && dock.pressedItem) dock.finishDrag()
            }
            onCanceled: {
              dock.cancelDrag()
              Qt.callLater(dock.clearDrag)
            }
            onClicked: function(mouse) {
              if (dock.dragging || dock.dragCanceled) return
              if (mouse.button === Qt.RightButton) dock.contextRequested(dockSlot.item, mapToItem(null, mouse.x, mouse.y))
              else dock.activated(dockSlot.item, mouse.button === Qt.MiddleButton)
            }
          }
        }
      }
    }
  }

  Rectangle {
    visible: dock.dragging && dock.dropValid
    width: dock.vertical ? dock.effectiveIconSize : Math.max(2, Style.space(3) * dock.fitScale)
    height: dock.vertical ? Math.max(2, Style.space(3) * dock.fitScale) : dock.effectiveIconSize
    x: dock.vertical ? (parent.width - width) / 2 : dock.dropPos - width / 2
    y: dock.vertical ? dock.dropPos - height / 2 : (parent.height - height) / 2
    radius: Math.min(width, height) / 2
    color: Color.accent
    z: 10
  }

  Image {
    visible: dock.dragging
    x: dock.dragPoint.x - width / 2
    y: dock.dragPoint.y - height / 2
    width: dock.effectiveIconSize
    height: width
    source: dock.pressedItem && dock.iconSource ? dock.iconSource(dock.pressedItem.icon) : ""
    sourceSize.width: 128
    sourceSize.height: 128
    scale: 1.12
    opacity: dock.dropValid ? 1 : 0.6
    z: 20
  }
}
