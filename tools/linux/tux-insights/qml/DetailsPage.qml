// SPDX-License-Identifier: GPL-2.0-or-later
import QtQuick
import QtQuick.Layouts
import QtQuick.Controls as QQC2
import org.kde.kirigami as Kirigami

ColumnLayout {
    spacing: Kirigami.Units.smallSpacing
    GridLayout {
        Layout.leftMargin: Theme.gap
        Layout.rightMargin: Theme.gap
        Layout.topMargin: Theme.narrow ? 0 : Theme.gap
        columns: Theme.narrow ? 2 : 3
        columnSpacing: Kirigami.Units.largeSpacing
        rowSpacing: Kirigami.Units.smallSpacing
        QQC2.Label {
            visible: !Theme.narrow
            text: "Details"
            font.pixelSize: Kirigami.Units.gridUnit * 1.8
        }
        QQC2.Label {
            text: ins.threads.count + " of " + ins.threads.total + " threads"
            opacity: 0.75
            elide: Text.ElideRight
            horizontalAlignment: Theme.narrow ? Text.AlignLeft : Text.AlignRight
            Layout.fillWidth: true
        }
        SortBar {
            visible: Theme.narrow
            table: ins.threads
            Layout.maximumWidth: Kirigami.Units.gridUnit * 14
        }
        Kirigami.SearchField {
            Layout.columnSpan: Theme.narrow ? 2 : 1
            Layout.fillWidth: Theme.narrow
            Layout.preferredWidth: Kirigami.Units.gridUnit * 16
            Layout.minimumHeight: Theme.control
            placeholderText: "Name, TID, PID or wait channel"
            // the filter stays when this page closes and opens again
            Component.onCompleted: text = ins.threads.filter
            onTextChanged: ins.threads.filter = text
        }
    }
    DataTable {
        Layout.fillWidth: true
        Layout.fillHeight: true
        Layout.margins: Theme.narrow ? 0 : Theme.gap
        Layout.topMargin: 0
        model: ins.threads
        compact: true
        // Thread, CPU %, TID, State, Process, CPU, PID, Wait channel, then the scheduler's columns
        priority: [3, 6, 0, 4, 2, 5, 1, 15, 7, 8, 14, 12, 13, 9, 10, 11]
        flex: 3
    }
}
