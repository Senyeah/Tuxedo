// SPDX-License-Identifier: GPL-2.0-or-later
import SwiftUI

struct SettingsEntry: View {
    var body: some View { SettingsScreen() }
}

/// Storage opened from a low-space notice, outside Settings.
struct StorageEntry: View {
    @Environment(\.dismiss) private var dismiss

    var body: some View {
        NavigationStack {
            StorageScreen()
                .toolbar { ToolbarItem(placement: .confirmationAction) { Button("Done") { dismiss() } } }
        }
    }
}
