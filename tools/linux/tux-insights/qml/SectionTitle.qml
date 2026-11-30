// SPDX-License-Identifier: GPL-2.0-or-later
import QtQuick
import QtQuick.Layouts
import QtQuick.Controls as QQC2
import org.kde.kirigami as Kirigami

ColumnLayout {
    property alias text: label.text
    spacing: 2
    Layout.fillWidth: true
    Layout.topMargin: Kirigami.Units.largeSpacing
    QQC2.Label {
        id: label
        font.bold: true
        font.pointSize: Kirigami.Theme.defaultFont.pointSize * 1.15
    }
    Rectangle {
        Layout.fillWidth: true
        height: 1
        color: Qt.alpha(Kirigami.Theme.textColor, 0.2)
    }
}
