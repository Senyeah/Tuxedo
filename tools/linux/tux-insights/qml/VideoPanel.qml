// SPDX-License-Identifier: GPL-2.0-or-later
import QtQuick
import QtQuick.Layouts
import QtQuick.Controls as QQC2
import org.kde.kirigami as Kirigami
import TuxInsights

ResourcePanel {
    id: root
    // "dec" or "enc"
    property string kind: "dec"
    readonly property bool dec: kind === "dec"
    readonly property bool hostOk: m.host_ok === true
    title: dec ? "Video decode" : "Video encode"
    subtitle: m.video_hvcodec ? "hvcodec device present" : "No hvcodec device"
    accent: Theme.video

    HostNotice {}

    GraphFrame {
        series: ins.series(root.dec ? "vdec.busy" : "venc.busy")
        accent: Theme.video
        maxValue: 100
        graphHeight: Kirigami.Units.gridUnit * 10
        title: "Busy"
        format: function (v) { return fmt.percent(v) }
    }

    StatGrid {
        first: [
            {v: root.hostOk ? fmt.percent(root.dec ? m.vdec_busyPct : m.venc_busyPct) : fmt.na(), l: "Busy",
             t: root.hostOk ? fmt.exact(root.dec ? m.h_video_dec_ms : m.h_video_enc_ms) + " ms in the host codec in total" : ""},
            {v: root.hostOk ? fmt.num(root.dec ? m.h_video_dec_sessions : m.h_video_enc_sessions) : fmt.na(), l: "Sessions now"},
            {v: root.hostOk ? fmt.perSec(root.dec ? m.r_video_dec_frames : m.r_video_enc_frames) : fmt.na(), l: "Frames",
             t: root.hostOk ? fmt.exact(root.dec ? m.h_video_dec_frames : m.h_video_enc_frames) + " in total" : ""},
            {v: root.hostOk ? fmt.bps((root.dec ? m.vdec_bitrate : m.venc_bitrate) / 8) : fmt.na(), l: "Bitrate",
             t: root.hostOk ? fmt.exact(root.dec ? m.h_video_dec_bytes : m.h_video_enc_bytes) + " compressed bytes in total" : ""}
        ]
        second: [
            {v: m.video_hvcodec ? "Present" : "Not found", l: "hvcodec device", t: "PCI 1af4:107f"},
            {v: root.hostOk ? fmt.num(m.h_video_contexts) : fmt.na(), l: "Open connections"},
            {v: root.hostOk ? fmt.perSec(m.r_video_messages) : fmt.na(), l: "Requests", t: root.hostOk ? fmt.exact(m.h_video_messages) + " in total" : ""},
            {v: root.hostOk ? fmt.num(m.h_video_errors) : fmt.na(), l: "Refused requests"}
        ]
    }

    SectionTitle {
        text: "Processes using VA-API"
    }
    ProcTable {
        procs: ins.videoProcs
        empty: "No process you can see uses VA-API, for decode or encode"
    }
}
