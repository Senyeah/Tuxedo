// SPDX-License-Identifier: GPL-2.0-or-later
import QtQuick
import QtQuick.Layouts
import QtQuick.Controls as QQC2
import org.kde.kirigami as Kirigami
import TuxInsights

ResourcePanel {
    id: root
    title: "Memory"
    subtitle: fmt.sizeKb(m.mem_total) + " in the guest"
    accent: Theme.memory
    readonly property bool hostOk: m.host_ok === true

    function kb(v) { return fmt.sizeKb(v) }
    function kbTip(v) { return fmt.exact(v) + " kB" }

    HostNotice {}

    GraphFrame {
        series: ins.series("mem")
        accent: Theme.memory
        maxValue: 100
        title: "Memory in use"
        format: function (v) { return fmt.sizeKb(m.mem_total) }
    }

    QQC2.Label {
        text: "Composition"
        font: Kirigami.Theme.smallFont
        opacity: 0.75
    }
    CompositionBar {
        frame: Theme.memory
        segments: [
            {l: "In use", v: m.mem_used, c: Theme.memory, s: kb(m.mem_used), t: kbTip(m.mem_used)},
            {l: "Buffers", v: m.mem_buffers, c: Theme.secondary, s: kb(m.mem_buffers), t: kbTip(m.mem_buffers)},
            {l: "Cache", v: m.mem_cache, c: Theme.disk, s: kb(m.mem_cache), t: kbTip(m.mem_cache)},
            {l: "Free", v: m.mem_free, c: Kirigami.Theme.disabledTextColor, s: kb(m.mem_free), t: kbTip(m.mem_free)}
        ]
    }

    StatGrid {
        first: [
            {v: kb(m.mem_used) , l: "In use", t: kbTip(m.mem_used)},
            {v: kb(m.mem_avail), l: "Available", t: kbTip(m.mem_avail)},
            {v: kb(m.mem_cache), l: "Cache", t: kbTip(m.mem_cache) + ", page cache and reclaimable slab"},
            {v: kb(m.mem_buffers), l: "Buffers", t: kbTip(m.mem_buffers)},
            {v: kb(m.mem_swapUsed) + " of " + kb(m.mem_swapTotal), l: "Swap in use", t: kbTip(m.mem_swapUsed) + " of " + kbTip(m.mem_swapTotal)},
            {v: kb(m.mem_dirty), l: "Dirty", t: kbTip(m.mem_dirty)},
            {v: kb(m.mem_shmem), l: "Shared", t: kbTip(m.mem_shmem)},
            {v: kb(m.mem_anon), l: "Anonymous", t: kbTip(m.mem_anon)}
        ]
        second: [
            {v: kb(m.mem_slab), l: "Slab", t: kbTip(m.mem_slab)},
            {v: kb(m.mem_pagetables), l: "Page tables", t: kbTip(m.mem_pagetables)},
            {v: kb(m.mem_writeback), l: "Writeback", t: kbTip(m.mem_writeback)},
            {v: fmt.percent(m.psi_mem_some10), l: "Pressure, some", t: "10 s " + fmt.fixed(m.psi_mem_some10, 2) + " %, 60 s " + fmt.fixed(m.psi_mem_some60, 2) + " %, 300 s " + fmt.fixed(m.psi_mem_some300, 2) + " %"},
            {v: m.psi_mem_hasFull ? fmt.percent(m.psi_mem_full10) : "-", l: "Pressure, full", t: "10 s " + fmt.fixed(m.psi_mem_full10, 2) + " %, 60 s " + fmt.fixed(m.psi_mem_full60, 2) + " %, 300 s " + fmt.fixed(m.psi_mem_full300, 2) + " %"},
            {v: root.hostOk ? fmt.size(m.h_host_footprint_mb * 1e6) : fmt.na(), l: "Host footprint", t: root.hostOk ? fmt.exact(m.h_host_footprint_mb) + " MB" : ""},
            {v: root.hostOk ? (m.h_host_avail_mb >= 0 ? fmt.size(m.h_host_avail_mb * 1e6) : fmt.na()) : fmt.na(), l: "Host memory left" || m.h_host_avail_mb < 0,
             t: root.hostOk ? fmt.exact(m.h_host_avail_mb) + " MB before the host stops the app" : ""},
            {v: root.hostOk ? fmt.num(m.h_host_mem_warnings) : fmt.na(), l: "Host memory warnings"}
        ]
    }
}
