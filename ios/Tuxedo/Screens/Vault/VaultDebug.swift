// SPDX-License-Identifier: GPL-2.0-or-later
#if DEBUG
import SwiftUI

/// Debug builds only: the vault's screens in a known state, with made-up entries that never reach the Keychain.
///   TUX_UI_VAULT=STATE, over the home screen:
///     list, empty            the list, with entries or none
///     locked, refused        the cover, before a check and after a refusal
///     detail, revealed       the first entry, its password hidden or shown
///     add, edit, generator   the editor for a new entry, for the first entry, and its password page
///     delete                 the question before a delete
///   TUX_UI_ROWS=off TUX_UI_ROUTE=page:0 TUX_UI_PAGE=protection TUX_UI_VAULT=linux   the Protection page of a made-up machine
///   TUX_UI_VAULT=linux-items|linux-item with the same   what Linux saved in it: the list, or an item that hides an entry
enum VaultDebug {
    static let state = ProcessInfo.processInfo.environment["TUX_UI_VAULT"]
    private nonisolated(unsafe) static var opened = false

    static var staysLocked: Bool { state == "locked" }
    static var refuses: Bool { state == "refused" }
    static var reveals: Bool { state == "revealed" }
    static var generates: Bool { state == "generator" }

    private static func id(_ n: UInt8) -> UUID { UUID(uuid: (0xF2, 0, 0, 0, 0, 0, 0x40, 0, 0x80, 0, 0, 0, 0, 0, 0, n)) }
    private static let day = Calendar.current.date(from: DateComponents(year: 2026, month: 11, day: 21)) ?? Date()

    static let rows: [(VaultEntry, VaultSecret)] = [
        (VaultEntry(id: id(1), title: "GitHub", user: "sam", website: "https://github.com", created: day), VaultSecret(password: "made-up-Example-1", notes: "Recovery codes are in the safe.")),
        (VaultEntry(id: id(2), title: "Home NAS", user: "sam", website: "sftp://nas.local", created: day), VaultSecret(password: "made-up-Example-2")),
        (VaultEntry(id: id(3), title: "Office Wi-Fi", created: day), VaultSecret(password: "made-up-Example-3")),
        (VaultEntry(id: id(4), title: "Bank", user: "sam@example.test", website: "bank.example.test", inLinux: false, created: day), VaultSecret(password: "made-up-Example-4")),
    ]

    private static func item(_ id: String, _ label: String, _ attributes: [String: String]) -> (id: String, meta: Data) {
        (id, (try? JSONSerialization.data(withJSONObject: ["label": label, "attributes": attributes])) ?? Data())
    }

    static let linuxItems: [(meta: (id: String, meta: Data), value: String)] = [
        (item(VaultItems.id(id(1), .password), "GitHub", ["server": "Passwords", "user": "GitHub", "type": "plaintext"]), "made-up-Example-5"),
        (item("i.login.0000000000000000000000000000000a", "Chromium Safe Storage", ["application": "chromium"]), "made-up-Example-6"),
        (item("i.login.0000000000000000000000000000000b", "", ["server": "Passwords", "user": "smb-server.local:-1", "type": "map"]), #"{"login":"sam","password":"made-up-Example-7"}"#),
    ]

    static var opensItems: Bool { state?.hasPrefix("linux-") == true }
    static var opensItem: WalletItem? { state == "linux-item" ? WalletItem(id: linuxItems[0].meta.id, meta: linuxItems[0].meta.meta) : nil }

    @MainActor static func start(_ c: MachinesController) {
        guard let state, VaultStore.fixture == nil else { return }
        VaultStore.fixture = state == "empty" ? [:] : Dictionary(uniqueKeysWithValues: rows.map { ($0.0.id, $0) })
        KeychainStore.fixture = linuxItems.map { ($0.meta.id, $0.meta.meta, Data($0.value.utf8)) }
        guard !state.hasPrefix("linux") else { return }
        DispatchQueue.main.asyncAfter(deadline: .now() + 0.8) { c.showVault = true }
    }

    static func open(path: inout [UUID], editing: inout VaultDraft?, removing: inout VaultEntry?) {
        guard !opened else { return }
        opened = true
        switch state {
        case "detail", "revealed": path = [id(1)]
        case "add", "generator": editing = VaultDraft()
        case "edit": editing = VaultDraft(rows[0].0, rows[0].1)
        case "delete": removing = rows[0].0
        default: break
        }
    }
}
#endif
