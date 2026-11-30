// SPDX-License-Identifier: GPL-2.0-or-later
import QtQuick
import QtQuick.Layouts
import QtQuick.Controls as QQC2
import org.kde.kirigami as Kirigami

// Stacked bar. Each segment: {l: label, v: value, c: colour, s: value text, t: tooltip}
ColumnLayout {
    id: root
    property var segments: []
    property color frame: Kirigami.Theme.highlightColor
    readonly property real total: {
        let t = 0
        for (const s of segments)
            t += s.v
        return t
    }
    spacing: Kirigami.Units.smallSpacing
    Layout.fillWidth: true

    Rectangle {
        Layout.fillWidth: true
        Layout.preferredHeight: Kirigami.Units.gridUnit * 1.8
        color: "transparent"
        border.width: 1
        border.color: Qt.alpha(root.frame, 0.8)
        Row {
            anchors.fill: parent
            anchors.margins: 1
            Repeater {
                model: root.segments
                delegate: Rectangle {
                    required property var modelData
                    width: root.total > 0 ? (parent.width) * modelData.v / root.total : 0
                    height: parent.height
                    color: Qt.alpha(modelData.c, 0.6)
                    HoverHandler {
                        id: hv
                    }
                    QQC2.ToolTip.visible: hv.hovered && (modelData.t ?? "") !== ""
                    QQC2.ToolTip.text: modelData.t ?? ""
                    QQC2.ToolTip.delay: 300
                }
            }
        }
    }
    Flow {
        Layout.fillWidth: true
        spacing: Kirigami.Units.gridUnit * 1.5
        Repeater {
            model: root.segments
            delegate: RowLayout {
                required property var modelData
                spacing: Kirigami.Units.smallSpacing
                Rectangle {
                    width: 10
                    height: 10
                    color: Qt.alpha(modelData.c, 0.6)
                    border.width: 1
                    border.color: modelData.c
                }
                QQC2.Label {
                    text: modelData.l + "  " + modelData.s
                    font: Kirigami.Theme.smallFont
                }
            }
        }
    }
}
