// SPDX-License-Identifier: GPL-2.0-or-later
import QtQuick
import QtQuick.Layouts
import QtQuick.Controls as QQC2
import org.kde.kirigami as Kirigami
import TuxInsights

ColumnLayout {
    id: root
    property string resource: "cpu"
    signal select(string key)
    spacing: 0
    readonly property bool hostOk: m.host_ok === true
    readonly property var resources: [
        {key: "cpu", series: "cpu", max: 100, accent: Theme.cpu},
        {key: "memory", series: "mem", max: 100, accent: Theme.memory},
        {key: "disk", series: "disk.active", max: 100, accent: Theme.disk},
        {key: "network", series: "net.tx", series2: "net.rx", max: 0, accent: Theme.network},
        {key: "gpu", series: "gpu.busy", max: 100, accent: Theme.gpu},
        {key: "vdec", series: "vdec.busy", max: 100, accent: Theme.video},
        {key: "venc", series: "venc.busy", max: 100, accent: Theme.video}
    ]

    function title(key) {
        switch (key) {
        case "cpu": return "CPU"
        case "memory": return "Memory"
        case "disk": return Theme.narrow ? "Disk" : "Disk 0 (" + (m.disk_name ?? "") + ")"
        case "network": return "Ethernet"
        case "gpu": return "GPU"
        case "vdec": return Theme.narrow ? "Decode" : "Video decode"
        default: return Theme.narrow ? "Encode" : "Video encode"
        }
    }
    // brief: one value, for the tiles of the narrow layout
    function caption(key, brief) {
        const na = brief ? "-" : fmt.na()
        switch (key) {
        case "cpu": return fmt.percent(m.cpu_util) + (brief ? "" : "  " + Math.round(m.cpu_count) + " vCPUs")
        case "memory": return brief ? fmt.percent(m.mem_usedPct)
            : fmt.fixed(m.mem_used * 1.024e-6, 1) + "/" + fmt.sizeKb(m.mem_total) + " (" + fmt.percent(m.mem_usedPct) + ")"
        case "disk": return m.disk_present ? fmt.percent(m.disk_active) : brief ? "-" : "No disk"
        case "network": return brief ? fmt.bps(m.net_txBps + m.net_rxBps) : "TX " + fmt.bps(m.net_txBps) + "\nRX " + fmt.bps(m.net_rxBps)
        case "gpu": return root.hostOk ? (brief ? "" : "3D ") + fmt.percent(m.gpu_busyPct) : na
        case "vdec": return root.hostOk ? fmt.percent(m.vdec_busyPct) : na
        default: return root.hostOk ? fmt.percent(m.venc_busyPct) : na
        }
    }

    Component {
        id: tileC
        Tile {
            required property var modelData
            required property int index
            brief: Theme.narrow
            // the CPU tile fills the row that seven tiles leave incomplete
            Layout.columnSpan: brief && index === 0 && !strip.oneRow ? (grid.columns === 4 ? 2 : 3) : 1
            title: root.title(modelData.key)
            caption: root.caption(modelData.key, brief)
            series: ins.series(modelData.series)
            series2: modelData.series2 ? ins.series(modelData.series2) : null
            maxValue: modelData.max
            accent: modelData.accent
            accent2: Theme.tertiary
            selected: root.resource === modelData.key
            onClicked: root.select(modelData.key)
        }
    }

    // Narrow: a grid of small tiles, or one row that scrolls where the window is short
    Flickable {
        id: strip
        readonly property bool oneRow: root.height < Kirigami.Units.gridUnit * 34
        readonly property real minTile: Kirigami.Units.gridUnit * (oneRow ? 7 : 5.6)
        function showSelected() {
            const i = root.resources.findIndex(r => r.key === root.resource)
            const step = contentWidth / grid.count
            contentX = Math.max(0, Math.min(contentWidth - width, i * step - (width - step) / 2))
        }
        onOneRowChanged: Qt.callLater(showSelected)
        onWidthChanged: Qt.callLater(showSelected)
        visible: Theme.narrow
        Layout.fillWidth: true
        Layout.leftMargin: Kirigami.Units.smallSpacing
        Layout.rightMargin: Kirigami.Units.smallSpacing
        Layout.preferredHeight: grid.implicitHeight
        contentWidth: grid.width
        contentHeight: height
        flickableDirection: Flickable.HorizontalFlick
        interactive: contentWidth > width
        clip: true
        GridLayout {
            id: grid
            readonly property int count: root.resources.length
            width: strip.oneRow ? Math.max(strip.width, count * (strip.minTile + columnSpacing)) : strip.width
            columns: strip.oneRow ? count : Math.max(3, Math.min(4, Math.floor(strip.width / strip.minTile)))
            columnSpacing: Kirigami.Units.smallSpacing
            rowSpacing: Kirigami.Units.smallSpacing
            uniformCellWidths: true
            Repeater {
                model: Theme.narrow ? root.resources : []
                delegate: tileC
            }
        }
    }

    RowLayout {
        Layout.fillWidth: true
        Layout.fillHeight: true
        spacing: 0
        QQC2.ScrollView {
            visible: !Theme.narrow
            Layout.fillHeight: true
            Layout.preferredWidth: Kirigami.Units.gridUnit * 13
            contentWidth: availableWidth
            QQC2.ScrollBar.horizontal.policy: QQC2.ScrollBar.AlwaysOff
            ColumnLayout {
                width: parent.width
                spacing: 2
                Repeater {
                    model: Theme.narrow ? [] : root.resources
                    delegate: tileC
                }
            }
        }
        Kirigami.Separator {
            visible: !Theme.narrow
            Layout.fillHeight: true
        }
        Loader {
            Layout.fillWidth: true
            Layout.fillHeight: true
            sourceComponent: ({cpu: cpuC, memory: memC, disk: diskC, network: netC, gpu: gpuC, vdec: decC, venc: encC})[root.resource]
        }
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
