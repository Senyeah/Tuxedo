// SPDX-License-Identifier: GPL-2.0-or-later
import SwiftUI

/// When to ask for Face ID, what leaving does, and which passwords Linux has.
struct ProtectionPage: View {
    let id: UUID
    @ObservedObject private var c = MachinesController.shared
    @ObservedObject private var machines = Machines.shared
    @AppStorage(AppApproval.Grace.key) private var graceSeconds = AppApproval.Grace.standard.rawValue
    @State private var passwords: Int?
    #if DEBUG
    @State private var debugItems = false
    @State private var debugOpened = false
    #endif

    var body: some View {
        if let m = c.machine(id) {
            List {
                Section("Ask for Face ID") {
                    ChoiceRows(items: [.init(value: RequireFaceID.eachLaunch, title: "As in Settings", subtitle: grace.title),
                                       .init(value: .everyReturn, title: "Every Return")],
                               selected: m.requireFaceID ?? .eachLaunch) { setFaceID($0, m) }
                }
                Section("When I Leave the Machine") {
                    ChoiceRows(items: [.init(value: OnClose.keepRunning, title: "Keep Running", subtitle: "iOS can kill Tuxedo in the background"),
                                       .init(value: .askMe, title: "Ask Me"),
                                       .init(value: .shutDown, title: "Shut Down")],
                               selected: m.onClose ?? .keepRunning) { choice in PageEdit.machine(id) { $0.onClose = choice } }
                }
                Section {
                    SwitchRow(title: "Share the Vault", subtitle: "Read-only in the KDE wallet and the Secret Service",
                              on: Binding(get: { m.sharesVault != false }, set: { setShares($0, m) }))
                    SwitchRow(title: "Unlock 1Password", subtitle: OnePasswordText.subtitle(shares: m.sharesVault != false, install: m.additionsReport?.caps.onePassword),
                              on: Binding(get: { m.sharesVault != false && m.unlocks1Password != false }, set: { setUnlocks($0, m) }))
                        .disabled(m.sharesVault == false)
                    NavigationLink { LinuxItemsPage(machine: id) } label: {
                        LabeledContent("Saved by Linux", value: passwords.map { "\($0)" } ?? "Unknown")
                    }
                } footer: {
                    Text("Any process of the guest user can read both while the machine is unlocked.")
                }
            }
            .listStyle(.insetGrouped)
            .pageColumn()
            .pageTitle("Protection")
            .onAppear { passwords = KeychainStore.items(of: id)?.count }
            #if DEBUG
            .navigationDestination(isPresented: $debugItems) { LinuxItemsPage(machine: id) }
            .task {
                guard VaultDebug.opensItems, !debugOpened else { return }
                debugOpened = true
                try? await Task.sleep(nanoseconds: 600_000_000)
                debugItems = true
            }
            #endif
        }
    }

    private var grace: AppApproval.Grace { .read(graceSeconds) }

    /// Asking less often needs the same check as a shut down from the list.
    private func setFaceID(_ rule: RequireFaceID, _ m: VirtualMachine) {
        guard rule != (m.requireFaceID ?? .eachLaunch) else { return }
        let save = { PageEdit.machine(id) { $0.requireFaceID = rule } }
        if rule == .eachLaunch { c.guarded(.shutDown, m, save) } else { save() }
    }

    /// On gives this machine the passwords, so it asks as above.
    private func setShares(_ on: Bool, _ m: VirtualMachine) {
        let save = { PageEdit.machine(id) { $0.sharesVault = on } }
        if on { c.guarded(.shutDown, m, save) } else { save() }
    }

    private func setUnlocks(_ on: Bool, _ m: VirtualMachine) {
        let save = { PageEdit.machine(id) { $0.unlocks1Password = on } }
        if on { c.guarded(.shutDown, m, save) } else { save() }
    }
}
