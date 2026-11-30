// SPDX-License-Identifier: GPL-2.0-or-later
import QtQuick
import QtQuick.Layouts
import org.kde.kirigami as Kirigami

Kirigami.InlineMessage {
    Layout.fillWidth: true
    visible: !m.host_ok
    type: Kirigami.MessageType.Information
    text: "The host page is not available, so host values show Not available."
}
