// SPDX-License-Identifier: GPL-2.0-or-later
import SwiftUI

/// The one seam to Settings. Until SettingsScreen lands, it presents the present SettingsView; the merge swaps the body
/// for `SettingsScreen()`.
struct SettingsEntry: View {
    var body: some View { SettingsView() }
}
