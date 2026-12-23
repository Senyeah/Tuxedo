// SPDX-License-Identifier: GPL-2.0-or-later
import Security
import SwiftUI

/// When to ask for Face ID, what leaving does, and the passwords Linux keeps.
struct ProtectionPage: View {
    let id: UUID
    @ObservedObject private var c = MachinesController.shared
    @ObservedObject private var machines = Machines.shared
    @State private var passwords: Int?

    var body: some View {
        if let m = c.machine(id) {
            List {
                Section("Ask for Face ID") {
                    ChoiceRows(items: [.init(value: RequireFaceID.eachLaunch, title: "Once for Each Launch"),
                                       .init(value: .everyReturn, title: "Every Return")],
                               selected: m.requireFaceID ?? .eachLaunch) { setFaceID($0, m) }
                }
                Section("When I Leave the Machine") {
                    ChoiceRows(items: [.init(value: OnClose.keepRunning, title: "Keep Running", subtitle: "iOS can still close Tuxedo in the background"),
                                       .init(value: .askMe, title: "Ask Me"),
                                       .init(value: .shutDown, title: "Shut Down")],
                               selected: m.onClose ?? .keepRunning) { choice in PageEdit.machine(id) { $0.onClose = choice } }
                }
                if let passwords {
                    Section {
                        LabeledContent("Passwords in the Keychain", value: "\(passwords)")
                    } footer: {
                        Text("Programs in Linux can read them while the machine runs.")
                    }
                }
            }
            .listStyle(.insetGrouped)
            .pageColumn()
            .pageTitle("Protection")
            .onAppear { passwords = Self.count(id) }
        }
    }

    /// Asking less often needs the same check as a shut down from the list.
    private func setFaceID(_ rule: RequireFaceID, _ m: VirtualMachine) {
        guard rule != (m.requireFaceID ?? .eachLaunch) else { return }
        let save = { PageEdit.machine(id) { $0.requireFaceID = rule } }
        if rule == .eachLaunch { c.guarded(.shutDown, m, save) } else { save() }
    }

    /// Attributes only: the items carry no access rule, so nothing prompts.
    private static func count(_ machine: UUID) -> Int? {
        let query = [kSecClass: kSecClassGenericPassword, kSecAttrService: WalletScope.service(machine),
                     kSecUseDataProtectionKeychain: true, kSecAttrSynchronizable: false,
                     kSecMatchLimit: kSecMatchLimitAll, kSecReturnAttributes: true] as CFDictionary
        var result: CFTypeRef?
        switch SecItemCopyMatching(query, &result) {
        case errSecSuccess: return (result as? [Any])?.count
        case errSecItemNotFound: return 0
        default: return nil
        }
    }
}
