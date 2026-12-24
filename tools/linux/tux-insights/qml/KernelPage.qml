// SPDX-License-Identifier: GPL-2.0-or-later
import QtQuick
import QtQuick.Layouts
import QtQuick.Controls as QQC2
import org.kde.kirigami as Kirigami
import TuxInsights

ResourcePanel {
    id: root
    title: "Kernel"
    subtitle: m.sys_kernel ?? ""
    accent: Theme.cpu

    StatGrid {
        first: [
            {v: m.sys_online || "-", l: "CPUs online"},
            {v: m.sys_possible || "-", l: "CPUs possible"}
        ]
        second: [
            {v: m.sys_present || "-", l: "CPUs present"},
            {v: fmt.num(m.sys_pagesize) + " B", l: "Page size"}
        ]
    }

    SectionTitle {
        text: "PSI"
    }
    // Narrow: the resources are the columns, so the six windows go down the page
    GridLayout {
        id: psi
        readonly property var resources: [{n: "CPU", k: "cpu"}, {n: "I/O", k: "io"}, {n: "Memory", k: "mem"}]
        readonly property var windows: [{n: "some 10 s", k: "some10"}, {n: "some 60 s", k: "some60"}, {n: "some 300 s", k: "some300"},
                                        {n: "full 10 s", k: "full10"}, {n: "full 60 s", k: "full60"}, {n: "full 300 s", k: "full300"}]
        readonly property var across: Theme.narrow ? resources : windows
        readonly property var down: Theme.narrow ? windows : resources
        function value(res, win) {
            const k = "psi_" + res.k + "_"
            return win.k.startsWith("full") && !m[k + "hasFull"] ? "-" : fmt.fixed(m[k + win.k], 2) + " %"
        }
        Layout.fillWidth: true
        columns: across.length + 1
        columnSpacing: Kirigami.Units.gridUnit
        rowSpacing: Kirigami.Units.smallSpacing
        Repeater {
            model: (psi.across.length + 1) * (psi.down.length + 1)
            delegate: QQC2.Label {
                required property int index
                readonly property int c: index % (psi.across.length + 1) - 1
                readonly property int r: Math.floor(index / (psi.across.length + 1)) - 1
                readonly property var col: psi.across[c]
                readonly property var row: psi.down[r]
                Layout.fillWidth: true
                font.bold: r < 0
                opacity: r < 0 ? 0.8 : 1
                horizontalAlignment: c < 0 ? Text.AlignLeft : Text.AlignRight
                text: r < 0 ? (col ? col.n : "") : c < 0 ? (row ? row.n : "")
                    : !col || !row ? "" : Theme.narrow ? psi.value(col, row) : psi.value(row, col)
            }
        }
    }

    SectionTitle {
        text: "vCPU topology"
    }
    DataTable {
        Layout.fillWidth: true
        model: ins.topology
        priority: [0, 2, 1, 3, 4]
        fit: true
    }

    SectionTitle {
        text: "Interrupts per second"
    }
    DataTable {
        Layout.fillWidth: true
        Layout.preferredHeight: fit ? implicitHeight : Kirigami.Units.gridUnit * 20
        model: ins.interrupts
        fit: Theme.finger
        compact: true
        priority: [1, 2, 0]
        flex: 1
    }

    SectionTitle {
        text: "Softirqs per second"
    }
    DataTable {
        Layout.fillWidth: true
        model: ins.softirqs
        fit: true
    }

    SectionTitle {
        text: "Scheduler"
    }
    DataTable {
        Layout.fillWidth: true
        model: ins.sched
        priority: [0, 1, 2, 7]
        fit: true
    }
}
