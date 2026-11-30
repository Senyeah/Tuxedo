// SPDX-License-Identifier: GPL-2.0-or-later
import QtQuick
import QtQuick.Layouts
import QtQuick.Controls as QQC2
import org.kde.kirigami as Kirigami

Kirigami.ApplicationWindow {
    id: root
    title: "Tuxedo Insights"
    width: Kirigami.Units.gridUnit * 72
    height: Kirigami.Units.gridUnit * 44
    minimumWidth: Kirigami.Units.gridUnit * 36
    minimumHeight: Kirigami.Units.gridUnit * 24
    visible: true

    pageStack.globalToolBar.style: Kirigami.ApplicationHeaderStyle.None
    pageStack.columnView.columnResizeMode: Kirigami.ColumnView.SingleColumn

    property string view: ""
    function pushView() {
        ins.setView(tabs.currentIndex, tabs.currentIndex === 0 ? view : "")
    }

    pageStack.initialPage: Kirigami.Page {
        padding: 0
        header: QQC2.TabBar {
            id: tabs
            currentIndex: startTab
            onCurrentIndexChanged: root.pushView()
            Repeater {
                model: ["Task Manager", "Engine", "Host", "Kernel", "Raw"]
                delegate: QQC2.TabButton {
                    required property string modelData
                    text: modelData
                    // the Plasma style binds this to a content item it leaves out
                    baselineOffset: 0
                }
            }
        }
        Loader {
            anchors.fill: parent
            sourceComponent: [tmC, engineC, hostC, kernelC, rawC][tabs.currentIndex]
        }
        Component {
            id: tmC
            TaskManager {
                page: startPage
                resource: startResource
                onViewChanged: {
                    root.view = view
                    root.pushView()
                }
                Component.onCompleted: {
                    root.view = view
                    root.pushView()
                }
            }
        }
        Component {
            id: engineC
            EnginePage {}
        }
        Component {
            id: hostC
            HostPage {}
        }
        Component {
            id: kernelC
            KernelPage {}
        }
        Component {
            id: rawC
            RawPage {}
        }
    }
}
