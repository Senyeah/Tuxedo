// SPDX-License-Identifier: GPL-2.0-or-later
import QtQuick
import QtQuick.Layouts
import QtQuick.Controls as QQC2
import org.kde.kirigami as Kirigami
import TuxInsights

ResourcePanel {
    id: root
    title: "Ethernet"
    subtitle: m.net_present ? m.net_name + ", virtio-net" : "No virtio-net device"
    accent: Theme.network
    readonly property bool hostOk: m.host_ok === true

    HostNotice {}

    GraphFrame {
        series: ins.series("net.tx")
        series2: ins.series("net.rx")
        accent: Theme.network
        accent2: Theme.tertiary
        title: "Throughput, TX"
        legend2: "RX"
        format: function (v) { return fmt.bps(v) }
    }

    StatGrid {
        first: [
            {v: fmt.bps(m.net_txBps), l: "TX", t: fmt.exact(m.net_txTotal) + " bytes sent in total"},
            {v: fmt.bps(m.net_rxBps), l: "RX", t: fmt.exact(m.net_rxTotal) + " bytes received in total"},
            {v: fmt.perSec(m.net_txPps), l: "TX packets"},
            {v: fmt.perSec(m.net_rxPps), l: "RX packets"},
            {v: fmt.num(m.net_errs), l: "Errors"},
            {v: fmt.num(m.net_drops), l: "Dropped"}
        ]
        second: [
            {v: root.hostOk ? fmt.perSec(m.r_net_tx_frames) : fmt.na(), l: "Host TX frames", t: root.hostOk ? fmt.exact(m.h_net_tx_frames) + " in total" : ""},
            {v: root.hostOk ? fmt.perSec(m.r_net_rx_frames) : fmt.na(), l: "Host RX frames", t: root.hostOk ? fmt.exact(m.h_net_rx_frames) + " in total" : ""},
            {v: root.hostOk ? fmt.num(m.h_net_dns_answered) : fmt.na(), l: "DNS answered"},
            {v: root.hostOk ? fmt.num(m.h_net_dns_unanswered) : fmt.na(), l: "DNS unanswered"}
        ]
    }
}
