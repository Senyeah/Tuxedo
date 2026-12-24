// SPDX-License-Identifier: GPL-2.0-or-later
import QtQuick
import QtQuick.Layouts
import QtQuick.Controls as QQC2
import org.kde.kirigami as Kirigami

// A title, a subtitle, and a scrolling column for the content.
Item {
    id: root
    property string title
    property string subtitle
    property color accent: Kirigami.Theme.highlightColor
    default property alias content: body.data

    QQC2.ScrollView {
        id: scroll
        anchors.fill: parent
        contentWidth: availableWidth
        clip: true

        ColumnLayout {
            id: column
            width: scroll.availableWidth
            spacing: Kirigami.Units.largeSpacing
            ColumnLayout {
                Layout.margins: Theme.narrow ? Theme.gap : Kirigami.Units.largeSpacing * 1.5
                Layout.fillWidth: true
                spacing: Kirigami.Units.largeSpacing

                // Narrow: the subtitle goes under the title
                GridLayout {
                    Layout.fillWidth: true
                    columns: Theme.narrow ? 1 : 2
                    rowSpacing: 0
                    QQC2.Label {
                        text: root.title
                        font.pixelSize: Kirigami.Units.gridUnit * (Theme.narrow ? 1.5 : 1.8)
                        elide: Text.ElideRight
                        Layout.fillWidth: true
                    }
                    QQC2.Label {
                        text: root.subtitle
                        font.pixelSize: Kirigami.Units.gridUnit * (Theme.narrow ? 0.9 : 1.1)
                        opacity: 0.8
                        wrapMode: Text.Wrap
                        maximumLineCount: 3
                        horizontalAlignment: Theme.narrow ? Text.AlignLeft : Text.AlignRight
                        elide: Text.ElideRight
                        Layout.fillWidth: Theme.narrow
                        Layout.maximumWidth: root.width * (Theme.narrow ? 1 : 0.55)
                    }
                }
                ColumnLayout {
                    id: body
                    Layout.fillWidth: true
                    spacing: Kirigami.Units.largeSpacing
                }
            }
        }
    }
}
