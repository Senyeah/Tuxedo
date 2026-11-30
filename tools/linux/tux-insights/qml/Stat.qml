// SPDX-License-Identifier: GPL-2.0-or-later
import QtQuick
import QtQuick.Layouts
import QtQuick.Controls as QQC2
import org.kde.kirigami as Kirigami

ColumnLayout {
    id: root
    property string value
    property string label
    property string tip
    property real valueSize: Kirigami.Units.gridUnit * 1.45
    spacing: 0
    Layout.minimumWidth: Kirigami.Units.gridUnit * 6
    Layout.fillWidth: true
    Layout.preferredWidth: Kirigami.Units.gridUnit * 8

    QQC2.Label {
        text: root.value
        font.pixelSize: root.valueSize
        Layout.fillWidth: true
        elide: Text.ElideRight
    }
    QQC2.Label {
        text: root.label
        font: Kirigami.Theme.smallFont
        opacity: 0.7
        Layout.fillWidth: true
        elide: Text.ElideRight
    }
    HoverHandler {
        id: hover
    }
    QQC2.ToolTip.visible: hover.hovered && root.tip !== ""
    QQC2.ToolTip.text: root.tip
    QQC2.ToolTip.delay: 500
}
