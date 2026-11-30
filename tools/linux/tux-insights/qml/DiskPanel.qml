// SPDX-License-Identifier: GPL-2.0-or-later
import QtQuick
import QtQuick.Layouts
import QtQuick.Controls as QQC2
import org.kde.kirigami as Kirigami
import TuxInsights

ResourcePanel {
    id: root
    title: "Disk 0 (" + (m.disk_name ?? "") + ")"
    subtitle: m.disk_present ? "Root disk" : "No disk found"
    accent: Theme.disk
    readonly property bool hostOk: m.host_ok === true

    HostNotice {}

    GraphFrame {
        series: ins.series("disk.active")
        accent: Theme.disk
        maxValue: 100
        graphHeight: Kirigami.Units.gridUnit * 7
        title: "Active time"
        format: function (v) { return fmt.percent(v) }
    }
    GraphFrame {
        series: ins.series("disk.read")
        series2: ins.series("disk.write")
        accent: Theme.disk
        accent2: Theme.secondary
        graphHeight: Kirigami.Units.gridUnit * 7
        title: "Disk transfer rate, read"
        legend2: "write"
        format: function (v) { return fmt.speed(v) }
    }

    StatGrid {
        first: [
            {v: fmt.percent(m.disk_active), l: "Active time", t: fmt.fixed(m.disk_active, 2) + " % of the time with a request in flight"},
            {v: fmt.millis(m.disk_resp), l: "Average response time", t: "Mean time of the reads and writes in the last sample"},
            {v: fmt.speed(m.disk_readBps), l: "Read speed", t: fmt.exact(m.disk_readTotal) + " bytes read in total"},
            {v: fmt.speed(m.disk_writeBps), l: "Write speed", t: fmt.exact(m.disk_writeTotal) + " bytes written in total"},
            {v: fmt.fixed(m.disk_queue, 2), l: "Average queue length"},
            {v: fmt.num(m.disk_inflight), l: "Requests in flight"},
            {v: fmt.perSec(m.disk_iopsRead), l: "Reads per second"},
            {v: fmt.perSec(m.disk_iopsWrite), l: "Writes per second"}
        ]
        second: [
            {v: root.hostOk ? fmt.millis(m.r_disk_read_ms) + "/s" : fmt.na(), l: "Host read time", t: root.hostOk ? fmt.exact(m.h_disk_read_ms) + " ms in total" : ""},
            {v: root.hostOk ? fmt.millis(m.r_disk_write_ms) + "/s" : fmt.na(), l: "Host write time", t: root.hostOk ? fmt.exact(m.h_disk_write_ms) + " ms in total" : ""},
            {v: root.hostOk ? fmt.perSec(m.r_disk_flushes) : fmt.na(), l: "Host flushes", t: root.hostOk ? fmt.exact(m.h_disk_flushes) + " in total" : ""},
            {v: root.hostOk ? fmt.perSec(m.r_disk_reads) : fmt.na(), l: "Host reads", t: root.hostOk ? fmt.exact(m.h_disk_reads) + " in total" : ""},
            {v: root.hostOk ? fmt.perSec(m.r_disk_writes) : fmt.na(), l: "Host writes", t: root.hostOk ? fmt.exact(m.h_disk_writes) + " in total" : ""},
            {v: m.psi_io_ok ? fmt.percent(m.psi_io_some10) : "-", l: "I/O pressure, some", t: "10 s " + fmt.fixed(m.psi_io_some10, 2) + " %, 60 s " + fmt.fixed(m.psi_io_some60, 2) + " %, 300 s " + fmt.fixed(m.psi_io_some300, 2) + " %"}
        ]
    }
}
