// SPDX-License-Identifier: GPL-2.0-or-later
import QtQuick
import QtQuick.Layouts
import QtQuick.Controls as QQC2
import org.kde.kirigami as Kirigami

ColumnLayout {
    spacing: Kirigami.Units.smallSpacing
    RowLayout {
        Layout.margins: Kirigami.Units.gridUnit
        Layout.bottomMargin: 0
        QQC2.Label {
            text: "Processes"
            font.pixelSize: Kirigami.Units.gridUnit * 1.8
        }
        Item {
            Layout.fillWidth: true
        }
        QQC2.Label {
            text: fmt.num(m.cpu_procs) + " processes, " + fmt.num(m.cpu_threads) + " threads"
            opacity: 0.75
        }
    }
    DataTable {
        Layout.fillWidth: true
        Layout.fillHeight: true
        Layout.margins: Kirigami.Units.gridUnit
        Layout.topMargin: 0
        model: ins.processes
        tree: true
    }
}
