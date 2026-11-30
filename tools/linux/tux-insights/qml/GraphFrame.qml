// SPDX-License-Identifier: GPL-2.0-or-later
import QtQuick
import QtQuick.Layouts
import QtQuick.Controls as QQC2
import org.kde.kirigami as Kirigami
import TuxInsights
import TuxInsightsItems

ColumnLayout {
    id: root
    property alias series: graph.series
    property alias series2: graph.series2
    property color accent: Kirigami.Theme.highlightColor
    property color accent2: Theme.secondary
    property alias maxValue: graph.maxValue
    property alias fill: graph.fill
    property string title
    property string legend2
    property var format: function (v) { return fmt.fixed(v, 0) }
    property real graphHeight: Kirigami.Units.gridUnit * 12
    spacing: 2
    Layout.fillWidth: true

    RowLayout {
        Layout.fillWidth: true
        QQC2.Label {
            text: root.title
            font: Kirigami.Theme.smallFont
            opacity: 0.75
        }
        Item {
            Layout.fillWidth: true
        }
        QQC2.Label {
            visible: root.legend2 !== ""
            text: root.legend2
            font: Kirigami.Theme.smallFont
            color: root.accent2
        }
        QQC2.Label {
            text: root.format(graph.shownMax)
            font: Kirigami.Theme.smallFont
            opacity: 0.75
        }
    }
    Graph {
        id: graph
        Layout.fillWidth: true
        Layout.preferredHeight: root.graphHeight
        Layout.minimumHeight: Kirigami.Units.gridUnit * 5
        color: root.accent
        color2: root.accent2
        gridColor: Qt.alpha(root.accent, 0.22)
        borderColor: Qt.alpha(root.accent, 0.75)
    }
    RowLayout {
        Layout.fillWidth: true
        QQC2.Label {
            text: "60 seconds"
            font: Kirigami.Theme.smallFont
            opacity: 0.75
        }
        Item {
            Layout.fillWidth: true
        }
        QQC2.Label {
            text: "0"
            font: Kirigami.Theme.smallFont
            opacity: 0.75
        }
    }
}
