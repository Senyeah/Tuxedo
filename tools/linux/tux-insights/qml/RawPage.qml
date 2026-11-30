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
        property alias textArea: area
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
        property bool paused: false
        // The text stays while it is selected, scrolled or paused, so reading and copying work
        readonly property bool busy: paused || textArea.selectionStart !== textArea.selectionEnd || flick.contentItem.contentY > 1
        function refresh(force) {
            const t = m.host_ok ? ins.hostJson : "Not available"
            if (t !== text && (force || !busy))
                text = t
        }
        Component.onCompleted: refresh(true)
        Connections {
            target: ins
            function onHostChanged() { hostPane.refresh(false) }
        }
        headerExtra: [
            Item {
                Layout.fillWidth: true
            },
            QQC2.CheckBox {
                text: "Pause"
                checked: hostPane.paused
                onToggled: hostPane.paused = checked
            },
            QQC2.Button {
                text: "Refresh"
                onClicked: hostPane.refresh(true)
            }
        ]
    }
    Pane {
        id: filePane
        QQC2.SplitView.fillWidth: true
        title: "File"
        property string path: "/proc/stat"
        function load() { ins.readFile(path) }
        Component.onCompleted: load()
        Connections {
            target: ins
            function onFileRead(p, t) {
                if (p !== filePane.path || t === filePane.text)
                    return
                const sv = filePane.flick.contentItem
                const y = sv.contentY
                filePane.text = t
                sv.contentY = y
            }
        }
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
            onTriggered: filePane.load()
        }
    }
}
