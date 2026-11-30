// SPDX-License-Identifier: GPL-2.0-or-later
import QtQuick
import QtQuick.Layouts
import org.kde.kirigami as Kirigami

// Two columns of stats. Each item: {v: value, l: label, t: tooltip}
// The delegates stay and read their item by index, so a new array each second only changes text.
RowLayout {
    id: root
    property var first: []
    property var second: []
    property int columns: 2
    property real ratio: 1.5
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
            model: root.first.length
            delegate: Stat {
                required property int index
                readonly property var item: root.first[index] ?? ({})
                value: item.v ?? ""
                label: item.l ?? ""
                tip: item.t ?? ""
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
        Layout.preferredWidth: root.ratio
        Repeater {
            model: root.second.length
            delegate: Stat {
                required property int index
                readonly property var item: root.second[index] ?? ({})
                value: item.v ?? ""
                label: item.l ?? ""
                tip: item.t ?? ""
            }
        }
    }
}
