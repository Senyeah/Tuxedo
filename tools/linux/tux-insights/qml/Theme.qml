// SPDX-License-Identifier: GPL-2.0-or-later
pragma Singleton
import QtQuick
import org.kde.kirigami as Kirigami

QtObject {
    readonly property color cpu: "#1e88c7"
    readonly property color memory: "#9b3fbf"
    readonly property color disk: "#4daa3b"
    readonly property color network: "#d27a2a"
    readonly property color gpu: "#2a9fb8"
    readonly property color video: "#c0457a"
    readonly property color engine: "#d1a31a"
    readonly property color host: "#5b7fd6"
    readonly property color secondary: "#e0662a"
    readonly property color tertiary: "#8a6bd6"

    // Set by the window. narrow: one column with no side bar. finger: rows and controls of at least 44 pixels.
    property bool narrow: false
    property bool finger: false
    readonly property real touch: 44
    readonly property real control: finger ? touch : 0
    readonly property real gap: narrow ? Kirigami.Units.largeSpacing : Kirigami.Units.gridUnit

    // Colour for a semantic tint from the models: ok warn bad info idle off dim
    function tint(t) {
        switch (t) {
        case "ok": return Kirigami.Theme.positiveTextColor;
        case "warn": return Kirigami.Theme.neutralTextColor;
        case "bad": return Kirigami.Theme.negativeTextColor;
        case "info": return Kirigami.Theme.linkColor;
        case "idle":
        case "off":
        case "dim": return Kirigami.Theme.disabledTextColor;
        default: return Kirigami.Theme.textColor;
        }
    }
}
