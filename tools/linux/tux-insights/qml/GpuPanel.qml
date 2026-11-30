// SPDX-License-Identifier: GPL-2.0-or-later
import QtQuick
import QtQuick.Layouts
import QtQuick.Controls as QQC2
import org.kde.kirigami as Kirigami
import TuxInsights

ResourcePanel {
    id: root
    title: "GPU"
    subtitle: root.hostOk ? (m.h_gpu_renderer ?? "") : "Not available"
    accent: Theme.gpu
    readonly property bool hostOk: m.host_ok === true
    readonly property bool accel: root.hostOk && m.h_gpu_accel > 0

    HostNotice {}

    GraphFrame {
        series: ins.series("gpu.busy")
        accent: Theme.gpu
        maxValue: 100
        graphHeight: Kirigami.Units.gridUnit * 8
        title: "3D"
        format: function (v) { return fmt.percent(v) }
    }
    GraphFrame {
        series: ins.series("gpu.frames")
        accent: Theme.gpu
        graphHeight: Kirigami.Units.gridUnit * 5
        title: "Frames per second"
        format: function (v) { return fmt.fixed(v, 0) }
    }

    StatGrid {
        first: [
            {v: root.accel ? fmt.percent(m.gpu_busyPct) : fmt.na(), l: "3D busy", t: root.accel ? fmt.exact(m.h_gpu_busy_ms) + " ms inside 3D requests in total" : ""},
            {v: root.hostOk ? fmt.perSec(m.r_gpu_frames) : fmt.na(), l: "Frames", t: root.hostOk ? fmt.exact(m.h_gpu_frames) + " in total" : ""},
            {v: root.accel ? fmt.perSec(m.r_gpu_requests) : fmt.na(), l: "Requests", t: root.accel ? fmt.exact(m.h_gpu_requests) + " in total" : ""},
            {v: root.accel ? fmt.perSec(m.r_gpu_fences) : fmt.na(), l: "Fences", t: root.accel ? fmt.exact(m.h_gpu_fences) + " in total" : ""},
            {v: root.accel ? fmt.num(m.h_gpu_errors) : fmt.na(), l: "Errors"},
            {v: root.accel ? fmt.millis(m.h_gpu_longest_ms) : fmt.na(), l: "Longest request", t: "A shader compile is one long request"}
        ]
        second: [
            {v: root.accel ? fmt.num(m.h_gpu_shader_hits) : fmt.na(), l: "Shader cache hits"},
            {v: root.accel ? fmt.num(m.h_gpu_shader_misses) : fmt.na(), l: "Shader cache misses"},
            {v: root.hostOk ? (m.h_gpu_accel > 0 ? "On" : "Off") : fmt.na(), l: "Graphics acceleration"},
            {v: root.hostOk ? (m.h_gpu_renderer ?? "-") : fmt.na(), l: "Renderer"}
        ]
    }

    SectionTitle {
        text: "Processes with a graphics device open"
    }
    ProcTable {
        procs: ins.gpuProcs
        empty: "No process you can see has a graphics device open"
    }
}
