// SPDX-License-Identifier: GPL-2.0-or-later
import QtQuick
import QtQuick.Layouts
import QtQuick.Controls as QQC2
import org.kde.kirigami as Kirigami

// Every column of one table row, from the bottom edge of the window. It follows the row while the table refreshes.
QQC2.Popup {
    id: root
    property var table
    property string key
    property var fields: []
    property string heading
    property bool gone: false

    function show(row) {
        key = table.rowKey(row)
        load(row)
        list.positionViewAtBeginning()
        open()
    }
    function load(row) {
        gone = row < 0
        if (gone)
            return
        fields = table.fields(row)
        heading = fields.length === 0 ? "" : fields[0].l === "Name" ? fields[0].v : fields[0].l + " " + fields[0].v
    }
    Connections {
        target: root.table
        enabled: root.opened
        function onDataChanged() { root.load(root.table.rowForKey(root.key)) }
        function onRowsRemoved() { root.load(root.table.rowForKey(root.key)) }
    }

    parent: QQC2.Overlay.overlay
    modal: true
    padding: 0
    width: Math.min(parent.width, Kirigami.Units.gridUnit * 34)
    height: Math.min(implicitHeight, parent.height - Kirigami.Units.gridUnit * 2)
    x: Math.round((parent.width - width) / 2)
    y: parent.height - height

    contentItem: ColumnLayout {
        spacing: 0
        RowLayout {
            Layout.fillWidth: true
            Layout.leftMargin: Kirigami.Units.gridUnit
            QQC2.Label {
                text: root.heading
                font.bold: true
                elide: Text.ElideRight
                Layout.fillWidth: true
            }
            QQC2.Label {
                visible: root.gone
                text: "Exited"
                color: Kirigami.Theme.disabledTextColor
            }
            QQC2.ToolButton {
                icon.name: "window-close"
                display: QQC2.AbstractButton.IconOnly
                text: "Close"
                Layout.preferredWidth: Theme.touch
                Layout.preferredHeight: Theme.touch
                onClicked: root.close()
            }
        }
        Kirigami.Separator {
            Layout.fillWidth: true
        }
        ListView {
            id: list
            Layout.fillWidth: true
            Layout.fillHeight: true
            Layout.bottomMargin: Kirigami.Units.smallSpacing
            implicitHeight: contentHeight
            clip: true
            boundsBehavior: Flickable.StopAtBounds
            QQC2.ScrollBar.vertical: QQC2.ScrollBar {}
            model: root.fields.length
            delegate: Rectangle {
                id: item
                required property int index
                readonly property var field: root.fields[index] ?? ({})
                width: list.width
                implicitHeight: texts.implicitHeight + Kirigami.Units.largeSpacing
                color: index % 2 ? Qt.alpha(Kirigami.Theme.textColor, 0.05) : "transparent"
                GridLayout {
                    id: texts
                    anchors.left: parent.left
                    anchors.right: parent.right
                    anchors.verticalCenter: parent.verticalCenter
                    anchors.leftMargin: Kirigami.Units.gridUnit
                    anchors.rightMargin: Kirigami.Units.gridUnit
                    columns: 2
                    rowSpacing: 0
                    QQC2.Label {
                        text: item.field.l ?? ""
                        opacity: 0.75
                    }
                    QQC2.Label {
                        text: item.field.v ?? ""
                        color: Theme.tint(item.field.c)
                        horizontalAlignment: Text.AlignRight
                        wrapMode: Text.WrapAtWordBoundaryOrAnywhere
                        Layout.fillWidth: true
                    }
                    QQC2.Label {
                        visible: text !== ""
                        text: item.field.t ?? ""
                        font: Kirigami.Theme.smallFont
                        opacity: 0.7
                        horizontalAlignment: Text.AlignRight
                        wrapMode: Text.WordWrap
                        Layout.columnSpan: 2
                        Layout.fillWidth: true
                    }
                }
            }
        }
    }
}
