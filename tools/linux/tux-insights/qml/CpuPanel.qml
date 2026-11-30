// SPDX-License-Identifier: GPL-2.0-or-later
import QtQuick
import QtQuick.Layouts
import QtQuick.Controls as QQC2
import org.kde.kirigami as Kirigami
import TuxInsights
import TuxInsightsItems

ResourcePanel {
    id: root
    title: "CPU"
    subtitle: Math.round(m.cpu_count) + " guest CPUs"
    accent: Theme.cpu

    readonly property bool hostOk: m.host_ok === true
    property bool logical: startLogical

    HostNotice {}

    RowLayout {
        Layout.fillWidth: true
        QQC2.Label {
            text: root.logical ? "% Utilization of each guest CPU" : "% Utilization over 60 seconds"
            opacity: 0.75
            font: Kirigami.Theme.smallFont
        }
        Item {
            Layout.fillWidth: true
        }
        QQC2.Switch {
            text: "Logical processors"
            checked: root.logical
            onToggled: root.logical = checked
        }
    }

    GraphFrame {
        visible: !root.logical
        series: ins.series("cpu")
        accent: Theme.cpu
        maxValue: 100
        title: "Utilization"
        format: function (v) { return fmt.percent(v) }
    }

    GridLayout {
        visible: root.logical
        Layout.fillWidth: true
        columns: Math.max(1, Math.floor(width / (Kirigami.Units.gridUnit * 14)))
        columnSpacing: Kirigami.Units.largeSpacing
        rowSpacing: Kirigami.Units.largeSpacing
        Repeater {
            model: Math.round(m.cpu_count)
            delegate: Rectangle {
                id: card
                required property int index
                readonly property var info: ins.cpus[index] ?? ({})
                Layout.fillWidth: true
                Layout.preferredWidth: 1
                implicitHeight: Kirigami.Units.gridUnit * 7
                color: "transparent"
                border.width: 1
                border.color: Qt.alpha(Theme.cpu, 0.5)
                radius: 3
                ColumnLayout {
                    anchors.fill: parent
                    anchors.margins: Kirigami.Units.smallSpacing + 2
                    spacing: Kirigami.Units.smallSpacing
                    RowLayout {
                        Layout.fillWidth: true
                        QQC2.Label {
                            text: "CPU " + (card.info.id ?? card.index)
                            font.bold: true
                        }
                        QQC2.Label {
                            text: card.info.kind ?? ""
                            opacity: 0.7
                        }
                        Item {
                            Layout.fillWidth: true
                        }
                        Rectangle {
                            visible: (card.info.state ?? "") !== ""
                            implicitWidth: stateLabel.implicitWidth + 14
                            implicitHeight: stateLabel.implicitHeight + 2
                            radius: height / 2
                            color: card.info.tint === "off" ? "transparent" : Qt.alpha(Theme.tint(card.info.tint), 0.2)
                            border.width: card.info.tint === "off" ? 1 : 0
                            border.color: Qt.alpha(Theme.tint(card.info.tint), 0.7)
                            QQC2.Label {
                                id: stateLabel
                                anchors.centerIn: parent
                                text: card.info.state ?? ""
                                font: Kirigami.Theme.smallFont
                                color: Theme.tint(card.info.tint)
                            }
                        }
                        QQC2.Label {
                            text: fmt.percent(card.info.util ?? 0)
                            font.bold: true
                        }
                    }
                    Graph {
                        Layout.fillWidth: true
                        Layout.fillHeight: true
                        series: ins.series("cpu." + (card.info.id ?? card.index))
                        maxValue: 100
                        color: Theme.cpu
                        gridColor: Qt.alpha(Theme.cpu, 0.2)
                        borderColor: Qt.alpha(Theme.cpu, 0.7)
                    }
                }
            }
        }
    }

    StatGrid {
        first: [
            {v: fmt.percent(m.cpu_util), l: "Utilization", t: fmt.fixed(m.cpu_util, 2) + " % busy over the last sample"},
            {v: fmt.num(m.cpu_procs), l: "Processes"},
            {v: fmt.num(m.cpu_threads), l: "Threads"},
            {v: fmt.num(m.cpu_fds), l: "File descriptors", t: "Limit " + fmt.exact(m.cpu_fdMax)},
            {v: fmt.uptime(m.cpu_uptime), l: "Up time", t: fmt.fixed(m.cpu_uptime, 2) + " s"},
            {v: fmt.num(m.cpu_ctxt), l: "Context switches/s", t: fmt.exact(m.cpu_ctxtTotal) + " since boot"},
            {v: fmt.num(m.cpu_intr), l: "Interrupts/s", t: fmt.exact(m.cpu_intrTotal) + " since boot"},
            {v: fmt.fixed(m.cpu_load1, 2), l: "Load average, 1 minute", t: fmt.fixed(m.cpu_load5, 2) + " over 5, " + fmt.fixed(m.cpu_load15, 2) + " over 15 minutes"}
        ]
        second: [
            {v: Math.round(m.cpu_count) + " (" + Math.round(m.cpu_big) + " big, " + Math.round(m.cpu_small) + " small)", l: "Guest CPUs"},
            {v: fmt.num(m.cpu_capBig) + " / " + fmt.num(m.cpu_capSmall), l: "Capacity, big / small"},
            {v: root.hostOk ? (m.h_host_model ?? "-") : fmt.na(), l: "Host device"},
            {v: root.hostOk && m.host_pcores >= 0 ? Math.round(m.host_pcores) + " / " + Math.round(m.host_ecores) : fmt.na(), l: "Host performance / efficiency cores"},
            {v: root.hostOk ? m.host_thermalText : fmt.na(), l: "Host thermal state"},
            {v: root.hostOk ? m.host_lowPowerText : fmt.na(), l: "Low Power Mode"},
            {v: root.hostOk && m.host_pshare >= 0 ? fmt.percent(m.host_pshare) : fmt.na(), l: "Time on performance cores",
             t: root.hostOk ? fmt.exact(m.h_host_pcore_ms) + " of " + fmt.exact(m.h_host_cpu_ms) + " ms" : ""},
            {v: root.hostOk ? fmt.num(m.h_host_stalls) : fmt.na(), l: "Host stalls",
             t: root.hostOk ? fmt.exact(m.h_host_stall_ms) + " ms in total, longest " + fmt.exact(m.h_host_stall_max_ms) + " ms" : ""}
        ]
    }

    SectionTitle {
        text: "Cores"
    }
    DataTable {
        Layout.fillWidth: true
        model: ins.cores
        fit: true
        compact: true
    }
}
