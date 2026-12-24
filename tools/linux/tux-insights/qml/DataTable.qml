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
    // Columns by importance: the table shows as many as fit, and a tap on a row shows all of them
    property var priority: []
    // the column that gives up width first, down to flexChars characters
    property int flex: -1
    property int flexChars: 18
    property var widths: []
    property int hidden: 0
    readonly property bool opens: Theme.finger || hidden > 0
    property real rowHeight: Math.max(Kirigami.Units.gridUnit * 1.65, Theme.control)
    spacing: 0
    Kirigami.Theme.colorSet: Kirigami.Theme.View
    Kirigami.Theme.inherit: false

    FontMetrics {
        id: fm
        font: root.compact ? Kirigami.Theme.smallFont : Kirigami.Theme.defaultFont
    }
    FontMetrics {
        id: bold
        font.pointSize: fm.font.pointSize
        font.bold: true
    }
    function baseWidth(c) {
        // the header is bold, and has the sort arrow
        const w = root.model.rightAligned(c) ? Math.max(fm.averageCharacterWidth, fm.advanceWidth("0")) : fm.averageCharacterWidth
        return Math.max(46, root.model.hintChars(c) * w + 10, bold.advanceWidth(root.model.headers()[c] ?? "") + 26)
    }
    function fitColumns() {
        const n = root.model.columnCount()
        const order = priority.filter(c => c < n)
        for (let c = 0; c < n; ++c)
            if (!order.includes(c))
                order.push(c)
        const avail = table.width - (fit ? 0 : 16)
        const w = new Array(n).fill(0)
        let used = 0, shown = 0
        for (const c of order) {
            const want = c === flex ? Math.min(baseWidth(c), flexChars * fm.averageCharacterWidth + 10) : baseWidth(c)
            if (shown > 0 && used + want > avail)
                break
            w[c] = want
            used += want
            ++shown
        }
        let left = Math.max(0, avail - used)
        if (flex >= 0 && w[flex] > 0) {
            const more = Math.min(left, baseWidth(flex) - w[flex])
            w[flex] += more
            left -= more
        }
        for (let c = 0; c < n; ++c)
            if (w[c] > 0)
                w[c] += left / shown
        widths = w
        hidden = n - shown
        table.forceLayout()
    }
    Component.onCompleted: fitColumns()
    Connections {
        target: root.model
        function onHintsChanged() { root.fitColumns() }
        function onModelReset() { root.fitColumns() }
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
            implicitHeight: Math.max(Kirigami.Units.gridUnit * 1.9, Theme.control)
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
        columnWidthProvider: function (c) { return root.widths[c] ?? 0 }
        rowHeightProvider: function () { return root.rowHeight }
        onWidthChanged: root.fitColumns()
        // the page scrolls, not a table that is as high as its rows
        interactive: !root.fit
        QQC2.ScrollBar.vertical: QQC2.ScrollBar {}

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
                    implicitWidth: Theme.finger ? 24 : 14
                    implicitHeight: 14
                    Kirigami.Icon {
                        anchors.centerIn: parent
                        width: 14
                        height: 14
                        visible: cell.expandable
                        source: cell.expanded ? "arrow-down" : "arrow-right"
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
                        height: Math.min(parent.height - 6, lbl.implicitHeight + 6)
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
            TapHandler {
                onTapped: point => {
                    if (cell.expandable && point.position.x < Math.max(24, Theme.control))
                        root.model.toggle(cell.row)
                    else if (root.opens)
                        sheet.show(cell.row)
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
    RowSheet {
        id: sheet
        table: root.model
    }
}
