// SPDX-License-Identifier: GPL-2.0-or-later
import SwiftUI

/// The seams to the Settings screens. Until they land, both present the present SettingsView; the merge swaps each body
/// for `SettingsScreen()` and `StorageScreen()` (with its Free Up Space sheet).
struct SettingsEntry: View {
    var body: some View { SettingsView() }
}

struct StorageEntry: View {
    var body: some View { SettingsView() }
}
