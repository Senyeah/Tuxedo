// SPDX-License-Identifier: GPL-2.0-or-later
import QtQuick
import QtQuick.Layouts
import QtQuick.Controls as QQC2
import org.kde.kirigami as Kirigami
import TuxInsights

ResourcePanel {
    id: root
    title: "Engine"
    subtitle: "Translator"
    accent: Theme.engine
    readonly property bool ok: m.host_ok === true
    readonly property bool detailOn: ok && m.host_detail === true

    function r(v, unit) { return ok ? fmt.perSec(v, unit) : fmt.na() }
    function tot(k) { return ok ? fmt.exact(m["h_engine_" + k]) + " in total" : "" }

    HostNotice {}

    RowLayout {
        Layout.fillWidth: true
        spacing: Kirigami.Units.gridUnit
        GraphFrame {
            Layout.preferredWidth: 1
            series: ins.series("engine.blocks")
            accent: Theme.engine
            graphHeight: Kirigami.Units.gridUnit * 8
            title: "Blocks run per second"
            format: function (v) { return fmt.perSec(v, "") }
        }
        GraphFrame {
            Layout.preferredWidth: 1
            series: ins.series("engine.translations")
            accent: Theme.engine
            graphHeight: Kirigami.Units.gridUnit * 8
            title: "Translations per second"
            format: function (v) { return fmt.perSec(v, "") }
        }
    }

    StatGrid {
        columns: 3
        first: [
            {v: root.r(m.r_engine_blocks_run), l: "Blocks run", t: root.tot("blocks_run")},
            {v: root.r(m.r_engine_translations), l: "Translations", t: root.tot("translations")},
            {v: root.r(m.r_engine_chained), l: "Chained exits", t: root.tot("chained")},
            {v: root.r(m.r_engine_exceptions), l: "Exceptions", t: root.tot("exceptions")},
            {v: root.r(m.r_engine_interrupts), l: "Interrupts", t: root.tot("interrupts")},
            {v: root.r(m.r_engine_tlb_flushes), l: "TLB flushes", t: root.tot("tlb_flushes")},
            {v: root.r(m.r_engine_wfi), l: "WFI exits", t: root.tot("wfi")},
            {v: root.r(m.r_engine_ijc_resets), l: "Branch cache resets", t: root.tot("ijc_resets")},
            {v: root.r(m.r_engine_flush_smc), l: "Dropped, guest wrote code", t: root.tot("flush_smc")},
            {v: root.r(m.r_engine_flush_ic), l: "Dropped, icache flush", t: root.tot("flush_ic")},
            {v: root.r(m.r_engine_flush_full), l: "Dropped, full reset", t: root.tot("flush_full")}
        ]
    }

    SectionTitle {
        text: "Caches"
    }
    UsageBar {
        accent: Theme.engine
        label: "Code cache"
        valueText: root.ok ? fmt.sizeKb(m.h_engine_jit_used_kb) + " of " + fmt.sizeKb(m.h_engine_jit_cap_kb) : fmt.na()
        ratio: root.ok && m.h_engine_jit_cap_kb > 0 ? m.h_engine_jit_used_kb / m.h_engine_jit_cap_kb : 0
        tip: root.ok ? fmt.exact(m.h_engine_jit_used_kb) + " of " + fmt.exact(m.h_engine_jit_cap_kb) + " kB" : ""
    }
    UsageBar {
        accent: Theme.engine
        label: "Block cache"
        valueText: root.ok ? fmt.num(m.h_engine_blocks_live) + " of " + fmt.num(m.h_engine_blocks_max) + " blocks" : fmt.na()
        ratio: root.ok && m.h_engine_blocks_max > 0 ? m.h_engine_blocks_live / m.h_engine_blocks_max : 0
    }

    SectionTitle {
        text: "Detailed counters"
    }
    RowLayout {
        Layout.fillWidth: true
        QQC2.Switch {
            text: "Detailed counters"
            checked: ins.detail
            onToggled: ins.detail = checked
        }
        QQC2.Label {
            text: "Detailed counters slow the machine down, and the host turns them off 120 seconds after the last read."
            opacity: 0.8
            wrapMode: Text.WordWrap
            Layout.fillWidth: true
        }
    }
    QQC2.Label {
        visible: ins.detail && root.ok && !root.detailOn
        text: "Waiting for the host to report detailed counters."
        opacity: 0.8
    }
    StatGrid {
        ratio: 1
        visible: ins.detail && root.detailOn
        first: [
            {v: fmt.percent(m.engine_translatePct), l: "Time translating", t: fmt.exact(m.h_engine_translate_ms) + " ms in total"},
            {v: fmt.perSec(m.r_engine_translated_insns), l: "Instructions translated", t: fmt.exact(m.h_engine_translated_insns) + " in total"},
            {v: fmt.perSec(m.r_engine_host_words), l: "Host words made", t: fmt.exact(m.h_engine_host_words) + " in total"},
            {v: fmt.perSec(m.r_engine_tr_waits), l: "Translation lock waits", t: fmt.exact(m.h_engine_tr_waits) + " in total, " + fmt.exact(m.h_engine_tr_wait_ms) + " ms"},
            {v: fmt.millis(m.r_engine_tr_wait_ms) + "/s", l: "Translation lock wait time"},
            {v: fmt.perSec(m.r_engine_dev_waits), l: "Device lock waits", t: fmt.exact(m.h_engine_dev_waits) + " in total, " + fmt.exact(m.h_engine_dev_wait_ms) + " ms"},
            {v: fmt.millis(m.r_engine_dev_wait_ms) + "/s", l: "Device lock wait time"},
            {v: fmt.perSec(m.r_engine_syncs), l: "TLB sync waits", t: fmt.exact(m.h_engine_syncs) + " in total, " + fmt.exact(m.h_engine_sync_ms) + " ms"}
        ]
        second: [
            {v: fmt.perSec(m.r_engine_dispatch_chain), l: "Dispatcher entries, link filled", t: fmt.exact(m.h_engine_dispatch_chain) + " in total"},
            {v: fmt.perSec(m.r_engine_dispatch_kick), l: "Dispatcher entries, kick", t: fmt.exact(m.h_engine_dispatch_kick) + " in total"},
            {v: fmt.perSec(m.r_engine_dispatch_exception), l: "Dispatcher entries, exception", t: fmt.exact(m.h_engine_dispatch_exception) + " in total"},
            {v: fmt.perSec(m.r_engine_dispatch_irq), l: "Dispatcher entries, interrupt", t: fmt.exact(m.h_engine_dispatch_irq) + " in total"},
            {v: fmt.perSec(m.r_engine_dispatch_cached), l: "Branch cache hits", t: fmt.exact(m.h_engine_dispatch_cached) + " in total"},
            {v: fmt.perSec(m.r_engine_dispatch_miss), l: "Branch cache misses", t: fmt.exact(m.h_engine_dispatch_miss) + " in total"}
        ]
    }
}
