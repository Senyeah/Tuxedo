// SPDX-License-Identifier: GPL-2.0-or-later
import QtQuick
import QtQuick.Layouts
import QtQuick.Controls as QQC2
import org.kde.kirigami as Kirigami

// A title, a subtitle on the right, and a scrolling column for the content.
Item {
    id: root
    property string title
    property string subtitle
    property color accent: Kirigami.Theme.highlightColor
    property alias headerExtra: extra.data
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
                Layout.margins: Kirigami.Units.largeSpacing * 1.5
                Layout.fillWidth: true
                spacing: Kirigami.Units.largeSpacing

                RowLayout {
                    Layout.fillWidth: true
                    QQC2.Label {
                        text: root.title
                        font.pixelSize: Kirigami.Units.gridUnit * 1.8
                        color: Kirigami.Theme.textColor
                    }
                    Item {
                        Layout.fillWidth: true
                    }
                    RowLayout {
                        id: extra
                    }
                    QQC2.Label {
                        text: root.subtitle
                        font.pixelSize: Kirigami.Units.gridUnit * 1.1
                        opacity: 0.8
                        elide: Text.ElideRight
                        Layout.maximumWidth: root.width * 0.55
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
