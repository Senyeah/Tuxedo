// SPDX-License-Identifier: GPL-2.0-or-later
import Foundation

/// When a first-boot password item goes. The Keychain calls are in FirstBootSecret.
enum FirstBootRules {
    /// An item older than this goes, machine or not.
    static let maxAge: TimeInterval = 7 * 24 * 3600

    struct Item: Equatable {
        var machine: UUID
        /// nil: the date could not be read.
        var created: Date?
    }

    /// The machines whose item the launch sweep deletes: no machine in the list, an unreadable date, or too old.
    /// A date in the future (the clock moved) counts as new.
    static func sweep(_ items: [Item], machines: Set<UUID>, now: Date, maxAge: TimeInterval = maxAge) -> [UUID] {
        items.filter { item in
            guard machines.contains(item.machine) else { return true }
            guard let created = item.created else { return true }
            return now.timeIntervalSince(created) > maxAge
        }.map(\.machine)
    }

    /// The item name for a machine: the same id the wallet uses, lower case.
    static func account(_ machine: UUID) -> String { machine.uuidString.lowercased() }

    static func machine(account: String) -> UUID? { UUID(uuidString: account) }
}
