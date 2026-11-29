import QtQuick
import qs.Commons

// A small context menu drawn inside the surface that opened it, so native
// keyboard routing and pointer dismissal work without a separate Wayland
// popup or focus grab. The owner handles arrow keys and Enter by changing
// currentIndex and calling activated; a click outside the card dismisses it.
//
// Each action is { label, action } plus, optionally:
//   kind: "toggle"   a switch on the right, drawn from checked
//   kind: "stepper"  − value + buttons (‹ value › with arrows set), which
//                    emit stepped(index, ±1); canDec / canInc dim a button
//   keep: true       the owner leaves the menu open after running it
Item {
  id: menu

  property var actions: []
  property int currentIndex: 0
  property point at: Qt.point(0, 0)
  property int rowHeight: Style.space(38)
  property real radius: Style.space(6)
  // With above set, the card opens upward from the point instead of downward.
  // With alignRight set, the card opens leftward from the point instead of rightward.
  property bool above: false
  property bool alignRight: false
  property alias card: card
  readonly property bool hasControls: actions.some(function(a) { return a.kind === "toggle" || a.kind === "stepper" })

  // Steps once on press, then repeats while held.
  component StepButton: Rectangle {
    id: button
    property string glyph: ""
    property bool active: true
    property color textColor: Color.menu.text
    signal step()
    signal hovered()
    width: Style.space(26)
    height: width
    radius: Style.space(6)
    opacity: active ? 1 : 0.35
    color: buttonMouse.pressed && active ? Util.alpha(Color.foreground, 0.28)
      : (buttonMouse.containsMouse && active ? Util.alpha(Color.foreground, 0.16) : "transparent")
    border.width: 1
    border.color: Util.alpha(textColor, 0.3)

    Text {
      anchors.centerIn: parent
      text: button.glyph
      color: button.textColor
      font.family: Style.font.family
      font.pixelSize: Style.font.body
      font.bold: true
    }

    Timer {
      id: repeat
      repeat: true
      onTriggered: {
        if (!button.active || !buttonMouse.pressed) { stop(); return }
        interval = 70
        button.step()
      }
    }

    MouseArea {
      id: buttonMouse
      anchors.fill: parent
      hoverEnabled: true
      preventStealing: true
      onEntered: button.hovered()
      onPressed: {
        if (!button.active) return
        button.step()
        repeat.interval = 400
        repeat.restart()
      }
      onReleased: repeat.stop()
      onCanceled: repeat.stop()
    }
  }

  signal activated(int index)
  signal stepped(int index, int delta)
  signal hovered(int index)
  signal dismissed()

  // Centers of a row and its stepper buttons in the menu's coordinates,
  // for status queries and tests.
  function rowGeometry(index) {
    var row = rowRepeater.itemAt(index)
    if (!row) return null
    function center(item) {
      var point = item.mapToItem(menu, item.width / 2, item.height / 2)
      return { x: point.x, y: point.y }
    }
    return { row: center(row), dec: row.kind === "stepper" ? center(row.decButton) : null,
      inc: row.kind === "stepper" ? center(row.incButton) : null }
  }

  anchors.fill: parent
  z: 100
  visible: actions.length > 0

  MouseArea {
    anchors.fill: parent
    acceptedButtons: Qt.AllButtons
    onClicked: menu.dismissed()
    onWheel: function(wheel) { wheel.accepted = true }
  }

  Rectangle {
    id: card
    x: Math.max(Style.space(8), Math.min(menu.alignRight ? menu.at.x - width - Style.space(8) : menu.at.x, menu.width - width - Style.space(8)))
    y: Math.max(Style.space(8), Math.min(menu.above ? menu.at.y - height - Style.space(8) : menu.at.y, menu.height - height - Style.space(8)))
    width: menu.hasControls ? Style.space(264) : Style.space(210)
    height: rows.height + Style.space(8)
    radius: menu.radius
    color: Color.menu.background
    border.width: 1
    border.color: Color.accent

    Column {
      id: rows
      anchors.centerIn: parent
      width: parent.width - Style.space(8)

      // Delegates are keyed by position, not by the action objects, so a
      // menu whose values change while open updates its rows in place and a
      // held stepper button keeps its press.
      Repeater {
        id: rowRepeater
        model: menu.actions.length
        delegate: Rectangle {
          id: row
          required property int index
          readonly property var entry: menu.actions[index] || ({})
          readonly property string kind: entry.kind || "action"
          readonly property bool selected: menu.currentIndex === index
          readonly property color textColor: selected ? Color.menu.selectedText : Color.menu.text
          readonly property Item decButton: decStep
          readonly property Item incButton: incStep
          width: rows.width
          height: menu.rowHeight
          radius: Math.max(0, menu.radius - Style.space(4))
          color: selected ? Color.menu.selectedBackground : "transparent"

          Text {
            anchors.left: parent.left
            anchors.right: parent.right
            anchors.leftMargin: Style.space(12)
            anchors.rightMargin: control.width + Style.space(16)
            anchors.verticalCenter: parent.verticalCenter
            text: row.entry.label || ""
            elide: Text.ElideRight
            color: row.textColor
            font.family: Style.font.family
            font.pixelSize: Style.font.body
          }

          MouseArea {
            anchors.fill: parent
            hoverEnabled: true
            onEntered: menu.hovered(row.index)
            onClicked: {
              if (row.kind !== "stepper") menu.activated(row.index)
              else if (row.entry.arrows) menu.stepped(row.index, 1)
            }

            Item {
              id: control
              anchors.right: parent.right
              anchors.rightMargin: Style.space(8)
              anchors.verticalCenter: parent.verticalCenter
              width: row.kind === "toggle" ? toggle.width : (row.kind === "stepper" ? stepper.width : 0)
              height: parent.height

              Rectangle {
                id: toggle
                visible: row.kind === "toggle"
                anchors.verticalCenter: parent.verticalCenter
                width: Style.space(34)
                height: Style.space(18)
                radius: height / 2
                color: row.entry.checked ? Color.accent : Util.alpha(Color.foreground, 0.2)

                Rectangle {
                  width: parent.height - Style.space(4)
                  height: width
                  radius: width / 2
                  anchors.verticalCenter: parent.verticalCenter
                  x: row.entry.checked ? parent.width - width - Style.space(2) : Style.space(2)
                  color: row.entry.checked ? Color.background : Color.menu.text
                  Behavior on x { NumberAnimation { duration: 110; easing.type: Easing.OutCubic } }
                }
              }

              Row {
                id: stepper
                visible: row.kind === "stepper"
                anchors.verticalCenter: parent.verticalCenter
                spacing: Style.space(4)

                StepButton {
                  id: decStep
                  glyph: row.entry.arrows ? "‹" : "−"
                  active: row.entry.canDec !== false
                  textColor: row.textColor
                  onHovered: menu.hovered(row.index)
                  onStep: menu.stepped(row.index, -1)
                }

                Text {
                  width: Style.space(66)
                  anchors.verticalCenter: parent.verticalCenter
                  horizontalAlignment: Text.AlignHCenter
                  textFormat: Text.PlainText
                  text: row.entry.value !== undefined ? String(row.entry.value) : ""
                  elide: Text.ElideRight
                  color: row.textColor
                  font.family: Style.font.family
                  font.pixelSize: Style.font.body
                }

                StepButton {
                  id: incStep
                  glyph: row.entry.arrows ? "›" : "+"
                  active: row.entry.canInc !== false
                  textColor: row.textColor
                  onHovered: menu.hovered(row.index)
                  onStep: menu.stepped(row.index, 1)
                }
              }
            }
          }
        }
      }
    }
  }
}
