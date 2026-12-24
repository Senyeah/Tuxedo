// SPDX-License-Identifier: GPL-2.0-or-later
import QtQuick
import QtQuick.Layouts
import QtQuick.Controls as QQC2
import org.kde.kirigami as Kirigami

ColumnLayout {
    spacing: Kirigami.Units.smallSpacing
    RowLayout {
        Layout.leftMargin: Theme.gap
        Layout.rightMargin: Theme.gap
        Layout.topMargin: Theme.narrow ? 0 : Theme.gap
        QQC2.Label {
            visible: !Theme.narrow
            text: "Processes"
            font.pixelSize: Kirigami.Units.gridUnit * 1.8
        }
        QQC2.Label {
            text: fmt.num(m.cpu_procs) + " processes, " + fmt.num(m.cpu_threads) + " threads"
            opacity: 0.75
            wrapMode: Text.WordWrap
            horizontalAlignment: Theme.narrow ? Text.AlignLeft : Text.AlignRight
            Layout.fillWidth: true
        }
        SortBar {
            visible: Theme.narrow
            table: ins.processes
            Layout.maximumWidth: Kirigami.Units.gridUnit * 14
        }
    }
    DataTable {
        Layout.fillWidth: true
        Layout.fillHeight: true
        Layout.margins: Theme.narrow ? 0 : Theme.gap
        Layout.topMargin: 0
        model: ins.processes
        tree: true
        // Name, CPU, RSS, PID, State, User, Threads
        priority: [0, 4, 5, 1, 3, 2, 6]
        flex: 0
    }
}
