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
    // brief: the title and the value above a small graph, for the narrow layout
    property bool brief: false
    signal clicked

    implicitHeight: Kirigami.Units.gridUnit * (brief ? 3.6 : 4)
    Layout.fillWidth: true
    radius: 3
    color: selected ? Qt.alpha(Kirigami.Theme.highlightColor, 0.22) : tap.hovered ? Qt.alpha(Kirigami.Theme.textColor, 0.07)
                                                                     : brief ? Qt.alpha(Kirigami.Theme.textColor, 0.04) : "transparent"
    border.width: selected ? 1 : 0
    border.color: Qt.alpha(Kirigami.Theme.highlightColor, 0.6)

    Accessible.role: Accessible.Button
    Accessible.name: title + ", " + caption
    Accessible.selected: selected
    Accessible.onPressAction: clicked()

    GridLayout {
        anchors.fill: parent
        anchors.margins: Kirigami.Units.smallSpacing + 2
        columns: root.brief ? 1 : 2
        columnSpacing: Kirigami.Units.largeSpacing
        rowSpacing: 2
        Graph {
            Layout.preferredWidth: root.brief ? -1 : Kirigami.Units.gridUnit * 4.5
            Layout.fillWidth: root.brief
            Layout.row: root.brief ? 1 : 0
            Layout.column: 0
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
        GridLayout {
            columns: root.brief ? 2 : 1
            rowSpacing: 0
            columnSpacing: 2
            Layout.row: 0
            Layout.column: root.brief ? 0 : 1
            Layout.fillWidth: true
            QQC2.Label {
                text: root.title
                font.bold: true
                font.pointSize: root.brief ? Kirigami.Theme.smallFont.pointSize : Kirigami.Theme.defaultFont.pointSize
                elide: Text.ElideRight
                Layout.fillWidth: true
            }
            QQC2.Label {
                text: root.caption
                font: Kirigami.Theme.smallFont
                opacity: root.brief ? 1 : 0.8
                elide: Text.ElideRight
                Layout.fillWidth: !root.brief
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
