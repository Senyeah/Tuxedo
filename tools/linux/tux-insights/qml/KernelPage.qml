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
            {v: fmt.num(m.sys_pagesize) + " bytes", l: "Page size"}
        ]
    }

    SectionTitle {
        text: "Pressure"
    }
    GridLayout {
        Layout.fillWidth: true
        columns: 7
        columnSpacing: Kirigami.Units.gridUnit
        rowSpacing: Kirigami.Units.smallSpacing
        Repeater {
            model: ["", "some 10 s", "some 60 s", "some 300 s", "full 10 s", "full 60 s", "full 300 s"]
            delegate: QQC2.Label {
                required property string modelData
                text: modelData
                font.bold: true
                opacity: 0.8
                Layout.fillWidth: true
                horizontalAlignment: Text.AlignRight
            }
        }
        Repeater {
            model: [
                {n: "CPU", k: "cpu"},
                {n: "I/O", k: "io"},
                {n: "Memory", k: "mem"}
            ]
            delegate: Repeater {
                id: row
                required property var modelData
                model: 7
                delegate: QQC2.Label {
                    required property int index
                    readonly property string k: "psi_" + row.modelData.k + "_"
                    readonly property var vals: [m[k + "some10"], m[k + "some60"], m[k + "some300"], m[k + "full10"], m[k + "full60"], m[k + "full300"]]
                    Layout.fillWidth: true
                    horizontalAlignment: index === 0 ? Text.AlignLeft : Text.AlignRight
                    text: index === 0 ? row.modelData.n : (index > 3 && !m[k + "hasFull"] ? "-" : fmt.fixed(vals[index - 1], 2) + " %")
                }
            }
        }
    }

    SectionTitle {
        text: "CPU capacity and topology"
    }
    DataTable {
        Layout.fillWidth: true
        model: ins.topology
        fit: true
    }

    SectionTitle {
        text: "Interrupts per second"
    }
    DataTable {
        Layout.fillWidth: true
        Layout.preferredHeight: Kirigami.Units.gridUnit * 20
        model: ins.interrupts
        compact: true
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
        fit: true
    }
}
