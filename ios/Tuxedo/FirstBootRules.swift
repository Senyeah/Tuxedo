// SPDX-License-Identifier: GPL-2.0-or-later
import Foundation

/// When a first-boot password item goes. The Keychain calls are in FirstBootSecret.
enum FirstBootRules {
    struct Item: Equatable {
        var machine: UUID
    }

    /// The launch sweep deletes the item of a machine that is not in the list, and no other. A listed machine keeps it as long as it needs it.
    static func sweep(_ items: [Item], machines: Set<UUID>) -> [UUID] {
        items.map(\.machine).filter { !machines.contains($0) }
    }

    /// The item name for a machine: the same id the wallet uses, lower case.
    static func account(_ machine: UUID) -> String { machine.uuidString.lowercased() }

    static func machine(account: String) -> UUID? { UUID(uuidString: account) }
}
