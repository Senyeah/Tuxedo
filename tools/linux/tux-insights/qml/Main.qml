// SPDX-License-Identifier: GPL-2.0-or-later
import QtQuick
import QtQuick.Layouts
import QtQuick.Controls as QQC2
import org.kde.kirigami as Kirigami
import TuxInsights

Kirigami.ApplicationWindow {
    id: root
    title: "Tuxedo Insights"
    readonly property real gu: Kirigami.Units.gridUnit
    // A phone's screen, in either orientation: the window opens maximized there
    readonly property bool smallScreen: Screen.width < gu * 50 || Screen.height < gu * 40
    width: Math.min(gu * 72, Screen.width)
    height: Math.min(gu * 44, Screen.height)
    // 400 pixels is the narrowest portrait screen (scale 3)
    minimumWidth: gu * 18
    minimumHeight: gu * 14
    visibility: smallScreen && startMaximized ? Window.Maximized : Window.Windowed

    Binding {
        target: Theme
        property: "narrow"
        value: root.width < root.gu * 50
    }
    Binding {
        target: Theme
        property: "finger"
        value: root.width < root.gu * 50 || root.height < root.gu * 36 || Kirigami.Settings.tabletMode
    }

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
            Binding on contentHeight {
                when: Theme.finger
                value: Theme.touch
            }
            Repeater {
                id: tabNames
                // no binding in the model: a new model selects the first tab again
                model: ["Task Manager", "Engine", "Host", "Kernel", "Raw"]
                delegate: QQC2.TabButton {
                    required property string modelData
                    required property int index
                    text: Theme.narrow && index === 0 ? "Tasks" : modelData
                    width: Theme.narrow ? tabs.width / tabNames.count : implicitWidth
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
