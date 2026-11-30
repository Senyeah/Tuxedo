// SPDX-License-Identifier: GPL-2.0-or-later
import QtQuick
import QtQuick.Layouts
import QtQuick.Controls as QQC2
import org.kde.kirigami as Kirigami
import TuxInsights

ResourcePanel {
    id: root
    title: "Ethernet"
    subtitle: m.net_present ? m.net_name : "No network device"
    accent: Theme.network
    readonly property bool hostOk: m.host_ok === true

    HostNotice {}

    GraphFrame {
        series: ins.series("net.tx")
        series2: ins.series("net.rx")
        accent: Theme.network
        accent2: Theme.secondary
        title: "Throughput, send"
        legend2: "receive"
        format: function (v) { return fmt.bps(v) }
    }

    StatGrid {
        first: [
            {v: fmt.bps(m.net_txBps), l: "Send", t: fmt.exact(m.net_txTotal) + " bytes sent in total"},
            {v: fmt.bps(m.net_rxBps), l: "Receive", t: fmt.exact(m.net_rxTotal) + " bytes received in total"},
            {v: fmt.perSec(m.net_txPps), l: "Packets sent"},
            {v: fmt.perSec(m.net_rxPps), l: "Packets received"},
            {v: fmt.num(m.net_errs), l: "Errors"},
            {v: fmt.num(m.net_drops), l: "Dropped"}
        ]
        second: [
            {v: root.hostOk ? fmt.perSec(m.r_net_tx_frames) : fmt.na(), l: "Host frames sent", t: root.hostOk ? fmt.exact(m.h_net_tx_frames) + " in total" : ""},
            {v: root.hostOk ? fmt.perSec(m.r_net_rx_frames) : fmt.na(), l: "Host frames received", t: root.hostOk ? fmt.exact(m.h_net_rx_frames) + " in total" : ""},
            {v: root.hostOk ? fmt.num(m.h_net_dns_answered) : fmt.na(), l: "DNS answered"},
            {v: root.hostOk ? fmt.num(m.h_net_dns_unanswered) : fmt.na(), l: "DNS unanswered"}
        ]
    }
}
