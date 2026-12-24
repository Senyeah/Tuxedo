// SPDX-License-Identifier: GPL-2.0-or-later
import QtQuick
import QtQuick.Layouts
import QtQuick.Controls as QQC2
import org.kde.kirigami as Kirigami

// A row of equal buttons, one of them selected. Each item: {key, label}
RowLayout {
    id: root
    property var items: []
    property string current
    signal picked(string key)
    spacing: Kirigami.Units.smallSpacing
    uniformCellSizes: true

    Repeater {
        model: root.items
        delegate: Rectangle {
            id: item
            required property var modelData
            readonly property bool selected: root.current === modelData.key
            Layout.fillWidth: true
            Layout.preferredHeight: Theme.touch
            radius: 5
            color: Qt.alpha(selected ? Kirigami.Theme.highlightColor : Kirigami.Theme.textColor, selected ? 0.22 : press.pressed ? 0.14 : 0.05)
            border.width: selected ? 1 : 0
            border.color: Qt.alpha(Kirigami.Theme.highlightColor, 0.6)
            Accessible.role: Accessible.PageTab
            Accessible.name: modelData.label
            Accessible.selected: selected
            Accessible.onPressAction: root.picked(modelData.key)
            QQC2.Label {
                anchors.fill: parent
                horizontalAlignment: Text.AlignHCenter
                verticalAlignment: Text.AlignVCenter
                text: item.modelData.label
                font.bold: item.selected
                fontSizeMode: Text.HorizontalFit
                minimumPixelSize: 10
                elide: Text.ElideRight
            }
            TapHandler {
                id: press
                onTapped: root.picked(item.modelData.key)
            }
        }
    }
}
