// SPDX-License-Identifier: GPL-2.0-or-later
import QtQuick
import QtQuick.Layouts
import QtQuick.Controls as QQC2
import org.kde.kirigami as Kirigami
import TuxInsights

RowLayout {
    id: root
    property string resource: "cpu"
    signal select(string key)
    spacing: 0
    readonly property bool hostOk: m.host_ok === true

    function memCaption() {
        return fmt.fixed(m.mem_used * 1.024e-6, 1) + "/" + fmt.sizeKb(m.mem_total) + " (" + fmt.percent(m.mem_usedPct) + ")"
    }

    QQC2.ScrollView {
        Layout.fillHeight: true
        Layout.preferredWidth: Kirigami.Units.gridUnit * 13
        contentWidth: availableWidth
        QQC2.ScrollBar.horizontal.policy: QQC2.ScrollBar.AlwaysOff
        ColumnLayout {
            width: parent.width
            spacing: 2
            Tile {
                title: "CPU"
                caption: fmt.percent(m.cpu_util) + "  " + Math.round(m.cpu_count) + " CPUs"
                series: ins.series("cpu")
                maxValue: 100
                accent: Theme.cpu
                selected: root.resource === "cpu"
                onClicked: root.select("cpu")
            }
            Tile {
                title: "Memory"
                caption: root.memCaption()
                series: ins.series("mem")
                maxValue: 100
                accent: Theme.memory
                selected: root.resource === "memory"
                onClicked: root.select("memory")
            }
            Tile {
                title: "Disk 0 (" + (m.disk_name ?? "") + ")"
                caption: m.disk_present ? fmt.percent(m.disk_active) : "Not found"
                series: ins.series("disk.active")
                maxValue: 100
                accent: Theme.disk
                selected: root.resource === "disk"
                onClicked: root.select("disk")
            }
            Tile {
                title: "Ethernet"
                caption: "S: " + fmt.bps(m.net_txBps) + "  R: " + fmt.bps(m.net_rxBps)
                series: ins.series("net.tx")
                series2: ins.series("net.rx")
                accent: Theme.network
                accent2: Theme.tertiary
                selected: root.resource === "network"
                onClicked: root.select("network")
            }
            Tile {
                title: "GPU"
                caption: root.hostOk ? "3D " + fmt.percent(m.gpu_busyPct) : "Not available"
                series: ins.series("gpu.busy")
                maxValue: 100
                accent: Theme.gpu
                selected: root.resource === "gpu"
                onClicked: root.select("gpu")
            }
            Tile {
                title: "Video decode"
                caption: root.hostOk ? fmt.percent(m.vdec_busyPct) : "Not available"
                series: ins.series("vdec.busy")
                maxValue: 100
                accent: Theme.video
                selected: root.resource === "vdec"
                onClicked: root.select("vdec")
            }
            Tile {
                title: "Video encode"
                caption: root.hostOk ? fmt.percent(m.venc_busyPct) : "Not available"
                series: ins.series("venc.busy")
                maxValue: 100
                accent: Theme.video
                selected: root.resource === "venc"
                onClicked: root.select("venc")
            }
        }
    }
    Kirigami.Separator {
        Layout.fillHeight: true
    }
    Loader {
        Layout.fillWidth: true
        Layout.fillHeight: true
        sourceComponent: ({cpu: cpuC, memory: memC, disk: diskC, network: netC, gpu: gpuC, vdec: decC, venc: encC})[root.resource]
    }
    Component {
        id: cpuC
        CpuPanel {}
    }
    Component {
        id: memC
        MemoryPanel {}
    }
    Component {
        id: diskC
        DiskPanel {}
    }
    Component {
        id: netC
        NetworkPanel {}
    }
    Component {
        id: gpuC
        GpuPanel {}
    }
    Component {
        id: decC
        VideoPanel {
            kind: "dec"
        }
    }
    Component {
        id: encC
        VideoPanel {
            kind: "enc"
        }
    }
}
