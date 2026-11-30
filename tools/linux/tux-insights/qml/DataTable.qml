// SPDX-License-Identifier: GPL-2.0-or-later
import QtQuick
import QtQuick.Layouts
import QtQuick.Controls as QQC2
import org.kde.kirigami as Kirigami
import TuxInsights

ColumnLayout {
    id: root
    property var model
    // fit: the table is as high as its rows, and the page scrolls
    property bool fit: false
    property bool tree: false
    // smaller text, for tables with many columns
    property bool compact: false
    property real rowHeight: Kirigami.Units.gridUnit * 1.65
    spacing: 0
    Kirigami.Theme.colorSet: Kirigami.Theme.View
    Kirigami.Theme.inherit: false

    FontMetrics {
        id: fm
        font: root.compact ? Kirigami.Theme.smallFont : Kirigami.Theme.defaultFont
    }
    function baseWidth(c) {
        return Math.max(46, root.model.hintChars(c) * fm.averageCharacterWidth + 10)
    }
    function extraWidth() {
        let total = 0
        const n = table.columns
        for (let i = 0; i < n; ++i)
            total += baseWidth(i)
        return n > 0 ? Math.max(0, (table.width - total - 16) / n) : 0
    }
    Connections {
        target: root.model
        function onHintsChanged() { table.forceLayout() }
    }

    QQC2.HorizontalHeaderView {
        id: header
        syncView: table
        Layout.fillWidth: true
        clip: true
        model: root.model
        delegate: Rectangle {
            id: head
            required property int column
            required property string display
            implicitHeight: Kirigami.Units.gridUnit * 1.9
            implicitWidth: 80
            color: Kirigami.Theme.alternateBackgroundColor
            Rectangle {
                anchors.bottom: parent.bottom
                width: parent.width
                height: 1
                color: Qt.alpha(Kirigami.Theme.textColor, 0.25)
            }
            RowLayout {
                anchors.fill: parent
                anchors.leftMargin: Kirigami.Units.smallSpacing + 2
                anchors.rightMargin: Kirigami.Units.smallSpacing
                spacing: 2
                QQC2.Label {
                    text: head.display
                    font.pointSize: fm.font.pointSize
                    font.bold: true
                    elide: Text.ElideRight
                    Layout.fillWidth: true
                    horizontalAlignment: root.model.rightAligned(head.column) ? Text.AlignRight : Text.AlignLeft
                }
                Kirigami.Icon {
                    visible: root.model.sortColumn === head.column
                    source: root.model.sortAscending ? "arrow-up" : "arrow-down"
                    implicitWidth: 12
                    implicitHeight: 12
                }
            }
            TapHandler {
                onTapped: root.model.sortBy(head.column)
            }
            HoverHandler {
                id: headHover
            }
            QQC2.ToolTip.visible: headHover.hovered && root.model.headerTip(head.column) !== ""
            QQC2.ToolTip.text: root.model.headerTip(head.column)
            QQC2.ToolTip.delay: 500
        }
    }
    TableView {
        id: table
        Layout.fillWidth: true
        Layout.fillHeight: !root.fit
        Layout.preferredHeight: root.fit ? contentHeight : -1
        clip: true
        model: root.model
        boundsBehavior: Flickable.StopAtBounds
        reuseItems: true
        columnWidthProvider: function (c) { return root.baseWidth(c) + root.extraWidth() }
        rowHeightProvider: function () { return root.rowHeight }
        onWidthChanged: forceLayout()
        QQC2.ScrollBar.vertical: QQC2.ScrollBar {}
        QQC2.ScrollBar.horizontal: QQC2.ScrollBar {}

        delegate: Rectangle {
            id: cell
            required property int row
            required property int column
            required property string display
            required property string tint
            required property string tip
            required property real heat
            required property int align
            required property int depth
            required property bool chip
            required property bool expandable
            required property bool expanded
            implicitHeight: root.rowHeight
            implicitWidth: 80
            readonly property color fg: Theme.tint(tint)
            color: heat > 0 ? Qt.alpha(Kirigami.Theme.highlightColor, Math.min(0.7, 0.08 + heat * 0.6))
                            : (row % 2 ? Kirigami.Theme.alternateBackgroundColor : Kirigami.Theme.backgroundColor)

            RowLayout {
                anchors.fill: parent
                anchors.leftMargin: Kirigami.Units.smallSpacing + 2 + (root.tree && cell.column === 0 ? cell.depth * 18 : 0)
                anchors.rightMargin: Kirigami.Units.smallSpacing + 2
                spacing: 4
                Item {
                    visible: root.tree && cell.column === 0
                    implicitWidth: 14
                    implicitHeight: 14
                    Kirigami.Icon {
                        anchors.fill: parent
                        visible: cell.expandable
                        source: cell.expanded ? "arrow-down" : "arrow-right"
                    }
                    TapHandler {
                        enabled: cell.expandable
                        onTapped: root.model.toggle(cell.row)
                    }
                }
                Item {
                    Layout.fillWidth: true
                    Layout.fillHeight: true
                    Rectangle {
                        visible: cell.chip
                        anchors.verticalCenter: parent.verticalCenter
                        x: cell.align === Qt.AlignRight ? parent.width - width : 0
                        width: lbl.implicitWidth + 14
                        height: parent.height - 6
                        radius: height / 2
                        color: cell.tint === "off" ? "transparent" : Qt.alpha(cell.fg, 0.2)
                        border.width: cell.tint === "off" ? 1 : 0
                        border.color: Qt.alpha(cell.fg, 0.7)
                    }
                    QQC2.Label {
                        id: lbl
                        anchors.fill: parent
                        anchors.leftMargin: cell.chip ? 7 : 0
                        anchors.rightMargin: cell.chip ? 7 : 0
                        text: cell.display
                        font.pointSize: fm.font.pointSize
                        color: cell.fg
                        elide: Text.ElideRight
                        verticalAlignment: Text.AlignVCenter
                        horizontalAlignment: cell.chip ? Text.AlignLeft : cell.align
                        font.bold: cell.chip
                    }
                }
            }
            HoverHandler {
                id: hover
            }
            QQC2.ToolTip.visible: hover.hovered && cell.tip !== ""
            QQC2.ToolTip.text: cell.tip
            QQC2.ToolTip.delay: 500
        }
    }
}
