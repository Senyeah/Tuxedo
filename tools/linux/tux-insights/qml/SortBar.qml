// SPDX-License-Identifier: GPL-2.0-or-later
import QtQuick
import QtQuick.Layouts
import QtQuick.Controls as QQC2
import org.kde.kirigami as Kirigami

// Sorts by any column, also one that the table has no room for.
RowLayout {
    id: root
    property var table
    spacing: Kirigami.Units.smallSpacing

    QQC2.Label {
        text: "Sort"
        opacity: 0.75
    }
    QQC2.ComboBox {
        id: combo
        Accessible.name: "Sort column"
        Layout.fillWidth: true
        Layout.minimumWidth: Kirigami.Units.gridUnit * 7
        Layout.maximumWidth: Kirigami.Units.gridUnit * 12
        Layout.minimumHeight: Theme.control
        model: root.table.headers()
        onActivated: index => root.table.setSort(index, !root.table.rightAligned(index))
        delegate: QQC2.ItemDelegate {
            required property string modelData
            required property int index
            width: ListView.view ? ListView.view.width : implicitWidth
            height: Math.max(implicitHeight, Theme.control)
            text: modelData
            highlighted: combo.highlightedIndex === index
        }
        Binding on currentIndex {
            value: root.table.sortColumn
        }
    }
    QQC2.ToolButton {
        icon.name: root.table.sortAscending ? "view-sort-ascending" : "view-sort-descending"
        text: root.table.sortAscending ? "Ascending" : "Descending"
        display: QQC2.AbstractButton.IconOnly
        Layout.preferredWidth: Theme.touch
        Layout.preferredHeight: Theme.touch
        onClicked: root.table.setSort(root.table.sortColumn, !root.table.sortAscending)
    }
}
