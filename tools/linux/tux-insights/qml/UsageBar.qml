// SPDX-License-Identifier: GPL-2.0-or-later
import QtQuick
import QtQuick.Layouts
import QtQuick.Controls as QQC2
import org.kde.kirigami as Kirigami

ColumnLayout {
    id: root
    property string label
    property string valueText
    property real ratio: 0
    property color accent: Kirigami.Theme.highlightColor
    property string tip
    spacing: 3
    Layout.fillWidth: true

    RowLayout {
        Layout.fillWidth: true
        QQC2.Label {
            text: root.label
        }
        Item {
            Layout.fillWidth: true
        }
        QQC2.Label {
            text: root.valueText
            opacity: 0.8
        }
    }
    Rectangle {
        Layout.fillWidth: true
        Layout.preferredHeight: Kirigami.Units.gridUnit * 0.9
        color: Qt.alpha(root.accent, 0.12)
        border.width: 1
        border.color: Qt.alpha(root.accent, 0.7)
        Rectangle {
            x: 1
            y: 1
            height: parent.height - 2
            width: Math.max(0, Math.min(1, root.ratio)) * (parent.width - 2)
            color: Qt.alpha(root.accent, 0.7)
        }
        HoverHandler {
            id: hv
        }
        QQC2.ToolTip.visible: hv.hovered && root.tip !== ""
        QQC2.ToolTip.text: root.tip
        QQC2.ToolTip.delay: 300
    }
}
