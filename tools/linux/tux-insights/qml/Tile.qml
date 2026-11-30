// SPDX-License-Identifier: GPL-2.0-or-later
import QtQuick
import QtQuick.Layouts
import QtQuick.Controls as QQC2
import org.kde.kirigami as Kirigami
import TuxInsights
import TuxInsightsItems

Rectangle {
    id: root
    property string title
    property string caption
    property color accent: Kirigami.Theme.highlightColor
    property color accent2: Theme.secondary
    property var series: null
    property var series2: null
    property real maxValue: 0
    property bool selected: false
    signal clicked

    implicitHeight: Kirigami.Units.gridUnit * 4
    Layout.fillWidth: true
    radius: 3
    color: selected ? Qt.alpha(Kirigami.Theme.highlightColor, 0.22) : tap.hovered ? Qt.alpha(Kirigami.Theme.textColor, 0.07) : "transparent"
    border.width: selected ? 1 : 0
    border.color: Qt.alpha(Kirigami.Theme.highlightColor, 0.6)

    RowLayout {
        anchors.fill: parent
        anchors.margins: Kirigami.Units.smallSpacing + 2
        spacing: Kirigami.Units.largeSpacing
        Graph {
            Layout.preferredWidth: Kirigami.Units.gridUnit * 4.5
            Layout.fillHeight: true
            series: root.series
            series2: root.series2
            maxValue: root.maxValue
            color: root.accent
            color2: root.accent2
            grid: false
            antialiasing: false
            gridColor: Qt.alpha(root.accent, 0.2)
            borderColor: Qt.alpha(root.accent, 0.8)
        }
        ColumnLayout {
            spacing: 0
            Layout.fillWidth: true
            QQC2.Label {
                text: root.title
                font.bold: true
                elide: Text.ElideRight
                Layout.fillWidth: true
            }
            QQC2.Label {
                text: root.caption
                font: Kirigami.Theme.smallFont
                opacity: 0.8
                elide: Text.ElideRight
                Layout.fillWidth: true
            }
        }
    }
    HoverHandler {
        id: tap
    }
    TapHandler {
        onTapped: root.clicked()
    }
}
