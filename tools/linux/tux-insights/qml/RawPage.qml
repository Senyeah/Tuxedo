// SPDX-License-Identifier: GPL-2.0-or-later
import QtQuick
import QtQuick.Layouts
import QtQuick.Controls as QQC2
import org.kde.kirigami as Kirigami

// Two panes side by side. Narrow: one pane, and two buttons that choose it.
ColumnLayout {
    id: root
    property string pane: "host"
    spacing: 0

    component Pane: ColumnLayout {
        id: pane
        property alias title: heading.text
        property alias text: area.text
        property alias headerExtra: extra.data
        property alias flick: scroll
        property alias textArea: area
        spacing: 0
        RowLayout {
            Layout.margins: Theme.gap
            Layout.topMargin: Theme.narrow ? 0 : Theme.gap
            Layout.bottomMargin: Kirigami.Units.smallSpacing
            QQC2.Label {
                id: heading
                visible: !Theme.narrow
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
            Layout.margins: Theme.gap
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

    Segments {
        visible: Theme.narrow
        Layout.fillWidth: true
        Layout.margins: Kirigami.Units.smallSpacing
        items: [{key: "host", label: "Host page"}, {key: "file", label: "File"}]
        current: root.pane
        onPicked: key => root.pane = key
    }
    QQC2.SplitView {
        Layout.fillWidth: true
        Layout.fillHeight: true
        orientation: Qt.Horizontal

        Pane {
            id: hostPane
            visible: !Theme.narrow || root.pane === "host"
            QQC2.SplitView.preferredWidth: Theme.narrow ? root.width : root.width * 0.45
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
                    Layout.minimumHeight: Theme.control
                    checked: hostPane.paused
                    onToggled: hostPane.paused = checked
                },
                QQC2.Button {
                    text: "Refresh"
                    Layout.minimumHeight: Theme.control
                    onClicked: hostPane.refresh(true)
                }
            ]
        }
        Pane {
            id: filePane
            visible: !Theme.narrow || root.pane === "file"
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
                    Accessible.name: "File path"
                    Layout.fillWidth: true
                    Layout.minimumHeight: Theme.control
                    delegate: QQC2.ItemDelegate {
                        required property string modelData
                        required property int index
                        width: ListView.view ? ListView.view.width : implicitWidth
                        height: Math.max(implicitHeight, Theme.control)
                        text: modelData
                        highlighted: combo.highlightedIndex === index
                    }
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
                    Layout.minimumHeight: Theme.control
                },
                QQC2.Button {
                    text: "Refresh"
                    Layout.minimumHeight: Theme.control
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
}
