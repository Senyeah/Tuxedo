// SPDX-License-Identifier: GPL-2.0-or-later
import QtQuick
import QtQuick.Layouts
import QtQuick.Controls as QQC2
import org.kde.kirigami as Kirigami
import TuxInsights

ResourcePanel {
    id: root
    title: "Host"
    subtitle: ok ? (m.h_host_model + ", " + (m.h_host_os ? "OS " + m.h_host_os : "")) : "Not available"
    accent: Theme.host
    readonly property bool ok: m.host_ok === true

    function na(v) { return ok ? v : fmt.na() }

    HostNotice {}

    GridLayout {
        Layout.fillWidth: true
        columns: Theme.narrow ? 1 : 2
        columnSpacing: Kirigami.Units.gridUnit
        rowSpacing: Kirigami.Units.largeSpacing
        GraphFrame {
            Layout.preferredWidth: 1
            series: ins.series("host.pshare")
            accent: Theme.host
            maxValue: 100
            graphHeight: Kirigami.Units.gridUnit * 7
            title: "P-core share of CPU time"
            format: function (v) { return fmt.percent(v) }
        }
        GraphFrame {
            Layout.preferredWidth: 1
            series: ins.series("host.stalls")
            accent: Theme.secondary
            graphHeight: Kirigami.Units.gridUnit * 7
            title: "Stalls per second"
            format: function (v) { return fmt.fixed(v, 1) }
        }
    }
    GraphFrame {
        series: ins.series("host.footprint")
        series2: ins.series("host.avail")
        accent: Theme.memory
        accent2: Theme.disk
        graphHeight: Kirigami.Units.gridUnit * 7
        title: "Footprint"
        legend2: "left to the jetsam limit"
        format: function (v) { return fmt.fixed(v, 0) + " MB" }
    }

    StatGrid {
        first: [
            {v: na(m.h_host_model ?? "-"), l: "Device model"},
            {v: na(m.h_host_os ?? "-"), l: "Host OS"},
            {v: na(m.host_pcores >= 0 ? Math.round(m.host_pcores) : fmt.na()), l: "P-cores"},
            {v: na(m.host_ecores >= 0 ? Math.round(m.host_ecores) : fmt.na()), l: "E-cores"},
            {v: na(m.host_thermalText), l: "Thermal state"},
            {v: na(m.host_lowPowerText), l: "Low Power Mode"},
            {v: na(fmt.num(m.h_host_mem_warnings)), l: "Memory warnings"}
        ]
        second: [
            {v: na(fmt.num(m.h_host_stalls)), l: "Stalls", t: root.ok ? "A 20 ms sleep that ends at least 50 ms late" : ""},
            {v: na(fmt.millis(m.h_host_stall_ms)), l: "Time stalled"},
            {v: na(fmt.millis(m.h_host_stall_max_ms)), l: "Longest stall"},
            {v: na(fmt.fixed(m.host_cpuCores, 2) + " cores"), l: "App CPU use", t: root.ok ? fmt.exact(m.h_host_cpu_ms) + " ms of CPU time in total" : ""},
            {v: na(m.host_pshare >= 0 ? fmt.percent(m.host_pshare) : fmt.na()), l: "P-core share of CPU time"},
            {v: na(fmt.num(m.h_host_footprint_mb) + " MB"), l: "Footprint"},
            {v: na(m.h_host_avail_mb >= 0 ? fmt.num(m.h_host_avail_mb) + " MB" : fmt.na()), l: "Memory left"}
        ]
    }

    SectionTitle {
        text: "Host threads"
    }
    DataTable {
        Layout.fillWidth: true
        // Name, CPU %, State, QoS
        priority: [0, 5, 3, 2, 6, 4, 1]
        flex: 0
        model: ins.hostThreads
        fit: true
    }
}
