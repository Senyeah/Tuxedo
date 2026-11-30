// SPDX-License-Identifier: GPL-2.0-or-later
import QtQuick
import QtQuick.Layouts
import QtQuick.Controls as QQC2
import org.kde.kirigami as Kirigami

// Short list of guest processes. Each: {pid, name, node}
ColumnLayout {
    id: root
    property var procs: []
    property string empty: "No process has a device open"
    spacing: 0
    Layout.fillWidth: true
    Kirigami.Theme.colorSet: Kirigami.Theme.View
    Kirigami.Theme.inherit: false

    Rectangle {
        Layout.fillWidth: true
        Layout.preferredHeight: Kirigami.Units.gridUnit * 1.9
        color: Kirigami.Theme.alternateBackgroundColor
        RowLayout {
            anchors.fill: parent
            anchors.leftMargin: Kirigami.Units.smallSpacing + 2
            QQC2.Label {
                text: "Process"
                font.bold: true
                Layout.preferredWidth: Kirigami.Units.gridUnit * 14
            }
            QQC2.Label {
                text: "PID"
                font.bold: true
                Layout.preferredWidth: Kirigami.Units.gridUnit * 5
            }
            QQC2.Label {
                text: "Device"
                font.bold: true
                Layout.fillWidth: true
            }
        }
    }
    Repeater {
        model: root.procs
        delegate: Rectangle {
            required property var modelData
            required property int index
            Layout.fillWidth: true
            Layout.preferredHeight: Kirigami.Units.gridUnit * 1.65
            color: index % 2 ? Kirigami.Theme.alternateBackgroundColor : Kirigami.Theme.backgroundColor
            RowLayout {
                anchors.fill: parent
                anchors.leftMargin: Kirigami.Units.smallSpacing + 2
                QQC2.Label {
                    text: modelData.name
                    elide: Text.ElideRight
                    Layout.preferredWidth: Kirigami.Units.gridUnit * 14
                }
                QQC2.Label {
                    text: modelData.pid
                    Layout.preferredWidth: Kirigami.Units.gridUnit * 5
                }
                QQC2.Label {
                    text: "/dev/dri/" + modelData.node
                    Layout.fillWidth: true
                }
            }
        }
    }
    QQC2.Label {
        visible: root.procs.length === 0
        text: root.empty
        opacity: 0.7
        Layout.margins: Kirigami.Units.largeSpacing
    }
}
