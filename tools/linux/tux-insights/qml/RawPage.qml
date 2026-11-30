// SPDX-License-Identifier: GPL-2.0-or-later
import QtQuick
import QtQuick.Layouts
import QtQuick.Controls as QQC2
import org.kde.kirigami as Kirigami

QQC2.SplitView {
    id: root
    orientation: Qt.Horizontal

    component Pane: ColumnLayout {
        id: pane
        property alias title: heading.text
        property alias text: area.text
        property alias headerExtra: extra.data
        property alias flick: scroll
        spacing: 0
        RowLayout {
            Layout.margins: Kirigami.Units.gridUnit
            Layout.bottomMargin: Kirigami.Units.smallSpacing
            QQC2.Label {
                id: heading
                font.pixelSize: Kirigami.Units.gridUnit * 1.4
            }
            RowLayout {
                id: extra
                Layout.fillWidth: true
            }
        }
        QQC2.ScrollView {
            id: scroll
            Layout.fillWidth: true
            Layout.fillHeight: true
            Layout.margins: Kirigami.Units.gridUnit
            Layout.topMargin: 0
            QQC2.TextArea {
                id: area
                readOnly: true
                selectByMouse: true
                wrapMode: TextEdit.NoWrap
                font.family: "monospace"
                font.pointSize: Kirigami.Theme.defaultFont.pointSize * 0.95
                background: Rectangle {
                    color: Kirigami.Theme.backgroundColor
                    border.width: 1
                    border.color: Qt.alpha(Kirigami.Theme.textColor, 0.2)
                }
            }
        }
    }

    Pane {
        id: hostPane
        QQC2.SplitView.preferredWidth: root.width * 0.45
        QQC2.SplitView.minimumWidth: Kirigami.Units.gridUnit * 12
        title: "Host page"
        text: m.host_ok ? ins.hostJson : "Not available"
        Connections {
            target: hostPane
            function onTextChanged() {
                // keep the scroll position when the JSON refreshes
            }
        }
    }
    Pane {
        id: filePane
        QQC2.SplitView.fillWidth: true
        title: "File"
        property string path: "/proc/stat"
        function load() { text = ins.readFile(path) }
        Component.onCompleted: load()
        headerExtra: [
            QQC2.ComboBox {
                id: combo
                editable: true
                Layout.fillWidth: true
                model: ins.rawFiles
                editText: filePane.path
                onAccepted: {
                    filePane.path = editText
                    filePane.load()
                }
                onActivated: {
                    filePane.path = currentText
                    filePane.load()
                }
            },
            QQC2.CheckBox {
                id: live
                text: "Live"
            },
            QQC2.Button {
                text: "Refresh"
                onClicked: filePane.load()
            }
        ]
        Timer {
            running: live.checked
            interval: 1000
            repeat: true
            onTriggered: {
                const sv = filePane.flick.contentItem
                const y = sv.contentY
                filePane.load()
                sv.contentY = y
            }
        }
    }
}
