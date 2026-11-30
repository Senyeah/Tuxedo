// SPDX-License-Identifier: GPL-2.0-or-later
import QtQuick
import QtQuick.Layouts
import org.kde.kirigami as Kirigami

// Two columns of stats. Each item: {v: value, l: label, t: tooltip}
RowLayout {
    id: root
    property var first: []
    property var second: []
    property int columns: 2
    spacing: Kirigami.Units.gridUnit * 2
    Layout.fillWidth: true

    GridLayout {
        columns: root.columns
        columnSpacing: Kirigami.Units.gridUnit
        rowSpacing: Kirigami.Units.largeSpacing
        Layout.alignment: Qt.AlignTop
        Layout.fillWidth: true
        Layout.preferredWidth: 1
        Repeater {
            model: root.first
            delegate: Stat {
                required property var modelData
                value: modelData.v
                valueSize: modelData.small ? Kirigami.Units.gridUnit * 1.05 : Kirigami.Units.gridUnit * 1.45
                label: modelData.l
                tip: modelData.t ?? ""
            }
        }
    }
    GridLayout {
        columns: root.columns
        columnSpacing: Kirigami.Units.gridUnit
        rowSpacing: Kirigami.Units.largeSpacing
        Layout.alignment: Qt.AlignTop
        visible: root.second.length > 0
        Layout.fillWidth: true
        Layout.preferredWidth: 1.5
        Repeater {
            model: root.second
            delegate: Stat {
                required property var modelData
                value: modelData.v
                valueSize: modelData.small ? Kirigami.Units.gridUnit * 1.05 : Kirigami.Units.gridUnit * 1.45
                label: modelData.l
                tip: modelData.t ?? ""
            }
        }
    }
}
