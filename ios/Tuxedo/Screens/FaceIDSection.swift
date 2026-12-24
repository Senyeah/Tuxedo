// SPDX-License-Identifier: GPL-2.0-or-later
import SwiftUI

/// Settings: how long the Face ID approval stays after Tuxedo leaves the screen.
struct FaceIDSection: View {
    @AppStorage(AppApproval.Grace.key) private var seconds = AppApproval.Grace.standard.rawValue

    private var grace: AppApproval.Grace { .read(seconds) }

    var body: some View {
        Section {
            Picker(selection: Binding(get: { grace }, set: set)) {
                ForEach(AppApproval.Grace.allCases, id: \.self) { Text($0.title).tag($0) }
            } label: { Label("Ask for Face ID", systemImage: "faceid") }
                .adaptivePicker()
        } footer: {
            Text("One approval covers all machines and the vault. The timer starts when Tuxedo leaves the screen.")
        }
    }

    /// Asking later needs an approval, as in ProtectionPage.
    private func set(_ new: AppApproval.Grace) {
        guard new.rawValue > grace.rawValue else { seconds = new.rawValue; return }
        Task { if await AppLock.shared.ensure("Tuxedo", reason: "Change when Tuxedo asks for Face ID.") { seconds = new.rawValue } }
    }
}
