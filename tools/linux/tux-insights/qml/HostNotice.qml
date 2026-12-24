// SPDX-License-Identifier: GPL-2.0-or-later
import QtQuick
import QtQuick.Layouts
import org.kde.kirigami as Kirigami

Kirigami.InlineMessage {
    Layout.fillWidth: true
    visible: !m.host_ok
    type: Kirigami.MessageType.Information
    text: m.host_newer === true ? "The host page has a newer format. Update Tuxedo Insights from Tuxedo Additions."
                                : "No answer from http://10.0.2.4/.tux/insights. Host values are missing."
}
