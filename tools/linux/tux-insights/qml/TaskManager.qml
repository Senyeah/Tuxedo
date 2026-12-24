// SPDX-License-Identifier: GPL-2.0-or-later
import QtQuick
import QtQuick.Layouts
import QtQuick.Controls as QQC2
import org.kde.kirigami as Kirigami

ColumnLayout {
    id: root
    property string page: "performance"
    property string resource: "cpu"
    // What the sampler needs to read
    readonly property string view: page === "performance" ? resource : page
    readonly property var pages: [
        {key: "performance", label: "Performance", icon: "utilities-system-monitor"},
        {key: "processes", label: "Processes", icon: "view-list-tree"},
        {key: "details", label: "Details", icon: "view-list-details"}
    ]
    spacing: 0

    Segments {
        visible: Theme.narrow
        Layout.fillWidth: true
        Layout.margins: Kirigami.Units.smallSpacing
        items: root.pages
        current: root.page
        onPicked: key => root.page = key
    }
    RowLayout {
        Layout.fillWidth: true
        Layout.fillHeight: true
        spacing: 0
        Rectangle {
            visible: !Theme.narrow
            Layout.fillHeight: true
            Layout.preferredWidth: Kirigami.Units.gridUnit * 5.2
            color: Kirigami.Theme.alternateBackgroundColor
            ColumnLayout {
                anchors.fill: parent
                anchors.topMargin: Kirigami.Units.smallSpacing
                spacing: 2
                Repeater {
                    model: root.pages
                    delegate: Rectangle {
                        id: item
                        required property var modelData
                        readonly property bool current: root.page === modelData.key
                        Layout.fillWidth: true
                        Layout.preferredHeight: Kirigami.Units.gridUnit * 3.8
                        Layout.leftMargin: 4
                        Layout.rightMargin: 4
                        radius: 3
                        color: current ? Qt.alpha(Kirigami.Theme.highlightColor, 0.22) : hover.hovered ? Qt.alpha(Kirigami.Theme.textColor, 0.07) : "transparent"
                        Rectangle {
                            visible: item.current
                            width: 3
                            height: parent.height * 0.5
                            radius: 1.5
                            anchors.verticalCenter: parent.verticalCenter
                            color: Kirigami.Theme.highlightColor
                        }
                        ColumnLayout {
                            anchors.centerIn: parent
                            spacing: 2
                            Kirigami.Icon {
                                source: item.modelData.icon
                                implicitWidth: Kirigami.Units.iconSizes.smallMedium
                                implicitHeight: Kirigami.Units.iconSizes.smallMedium
                                Layout.alignment: Qt.AlignHCenter
                            }
                            QQC2.Label {
                                text: item.modelData.label
                                font: Kirigami.Theme.smallFont
                                Layout.alignment: Qt.AlignHCenter
                            }
                        }
                        HoverHandler {
                            id: hover
                        }
                        TapHandler {
                            onTapped: root.page = item.modelData.key
                        }
                    }
                }
                Item {
                    Layout.fillHeight: true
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
            sourceComponent: ({performance: perfC, processes: procC, details: detC})[root.page]
        }
    }
    Component {
        id: perfC
        PerformancePage {
            resource: root.resource
            onSelect: key => root.resource = key
        }
    }
    Component {
        id: procC
        ProcessesPage {}
    }
    Component {
        id: detC
        DetailsPage {}
    }
}
