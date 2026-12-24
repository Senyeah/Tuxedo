// SPDX-License-Identifier: GPL-2.0-or-later
import QtQuick
import QtQuick.Layouts
import org.kde.kirigami as Kirigami

// Two groups of stats side by side, or one grid of all where the width is short. Each item: {v: value, l: label, t: tooltip}
// The delegates stay and read their item by index, so a new array each second only changes text.
GridLayout {
    id: root
    property var first: []
    property var second: []
    property int perGroup: 2
    property real ratio: 1.5
    readonly property bool stacked: width < Kirigami.Units.gridUnit * 34
    readonly property int across: stacked ? Math.max(2, Math.floor(width / (Kirigami.Units.gridUnit * 9.5))) : perGroup
    columns: stacked ? 1 : 2
    columnSpacing: Kirigami.Units.gridUnit * 2
    rowSpacing: Kirigami.Units.largeSpacing
    Layout.fillWidth: true

    component Group: GridLayout {
        id: group
        property var items: []
        property alias even: group.uniformCellWidths
        columnSpacing: Kirigami.Units.gridUnit
        rowSpacing: Kirigami.Units.largeSpacing
        Layout.alignment: Qt.AlignTop
        Layout.fillWidth: true
        visible: items.length > 0
        Repeater {
            model: group.items.length
            delegate: Stat {
                required property int index
                readonly property var item: group.items[index] ?? ({})
                value: item.v ?? ""
                label: item.l ?? ""
                tip: item.t ?? ""
            }
        }
    }
    Group {
        items: root.stacked ? root.first.concat(root.second) : root.first
        columns: root.across
        even: root.stacked
        Layout.preferredWidth: 1
    }
    Group {
        items: root.stacked ? [] : root.second
        columns: root.across
        Layout.preferredWidth: root.ratio
    }
}
