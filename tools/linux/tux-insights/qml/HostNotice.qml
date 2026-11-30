// SPDX-License-Identifier: GPL-2.0-or-later
import QtQuick
import QtQuick.Layouts
import org.kde.kirigami as Kirigami

Kirigami.InlineMessage {
    Layout.fillWidth: true
    visible: !m.host_ok
    type: Kirigami.MessageType.Information
    text: m.host_newer === true ? "This version of Tuxedo sends a newer host page. Update Tuxedo Insights."
                                : "The host page is not available, so host values show Not available."
}
