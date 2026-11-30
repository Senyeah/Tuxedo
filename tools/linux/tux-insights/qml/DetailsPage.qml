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
        spacing: Kirigami.Units.largeSpacing
        QQC2.Label {
            text: "Details"
            font.pixelSize: Kirigami.Units.gridUnit * 1.8
        }
        Item {
            Layout.fillWidth: true
        }
        QQC2.Label {
            text: ins.threads.count + " of " + ins.threads.total + " threads"
            opacity: 0.75
        }
        Kirigami.SearchField {
            Layout.preferredWidth: Kirigami.Units.gridUnit * 16
            placeholderText: "Filter by name, TID, PID or wait channel"
            onTextChanged: ins.threads.filter = text
        }
    }
    DataTable {
        Layout.fillWidth: true
        Layout.fillHeight: true
        Layout.margins: Kirigami.Units.gridUnit
        Layout.topMargin: 0
        model: ins.threads
        compact: true
    }
}
