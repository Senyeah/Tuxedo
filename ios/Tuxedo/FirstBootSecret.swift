// SPDX-License-Identifier: GPL-2.0-or-later
import Foundation
import LocalAuthentication
import Security

/// The account password between Create and the first start (design 3.3b). One item for each machine, this device only,
/// not synced, and with Face ID or the passcode when asked. A second item with no rule holds the date, so the launch
/// sweep can list items without a prompt (an item with a rule refuses a listing: -25308).
enum FirstBootSecret {
    static let service = "nz.jackgreenhill.tuxedo.firstboot"
    static let indexService = "nz.jackgreenhill.tuxedo.firstboot.index"

    enum Failure: Error, Equatable { case status(OSStatus) }

    private static func query(_ service: String, _ machine: UUID) -> [CFString: Any] {
        [kSecClass: kSecClassGenericPassword, kSecAttrService: service, kSecAttrAccount: FirstBootRules.account(machine),
         kSecUseDataProtectionKeychain: true, kSecAttrSynchronizable: false]
    }

    /// Replaces any item of the machine. Throws when the Keychain refuses; nothing stays then.
    static func write(_ password: String, machine: UUID, protectedByFaceID: Bool, now: Date = Date()) throws {
        delete(machine)
        var index = query(indexService, machine)
        index[kSecValueData] = Data(String(now.timeIntervalSince1970).utf8)
        index[kSecAttrAccessible] = kSecAttrAccessibleWhenUnlockedThisDeviceOnly
        var status = SecItemAdd(index as CFDictionary, nil)
        guard status == errSecSuccess else { throw Failure.status(status) }
        var item = query(service, machine)
        item[kSecValueData] = Data(password.utf8)
        if protectedByFaceID {
            var error: Unmanaged<CFError>?
            guard let access = SecAccessControlCreateWithFlags(nil, kSecAttrAccessibleWhenUnlockedThisDeviceOnly, .userPresence, &error) else {
                delete(machine)
                throw Failure.status(errSecParam)
            }
            item[kSecAttrAccessControl] = access
        } else {
            item[kSecAttrAccessible] = kSecAttrAccessibleWhenUnlockedThisDeviceOnly
        }
        status = SecItemAdd(item as CFDictionary, nil)
        guard status == errSecSuccess else {
            delete(machine)
            throw Failure.status(status)
        }
    }

    /// The password, or nil. With a Face ID rule the system asks; `reason` is the prompt text. Pass a context that just
    /// passed a check to avoid a second prompt.
    static func read(machine: UUID, reason: String, context: LAContext? = nil) -> String? {
        var q = query(service, machine)
        q[kSecReturnData] = true
        q[kSecMatchLimit] = kSecMatchLimitOne
        let ctx = context ?? LAContext()
        ctx.localizedReason = reason
        q[kSecUseAuthenticationContext] = ctx
        var result: CFTypeRef?
        guard SecItemCopyMatching(q as CFDictionary, &result) == errSecSuccess, let data = result as? Data else { return nil }
        return String(data: data, encoding: .utf8)
    }

    /// Both items. Deleting never asks for Face ID.
    static func delete(_ machine: UUID) {
        for s in [service, indexService] {
            let status = SecItemDelete(query(s, machine) as CFDictionary)
            if status != errSecSuccess && status != errSecItemNotFound { TuxLog.log("firstboot", "delete: keychain status \(status)") }
        }
    }

    /// An item exists, without reading it (no prompt): the index item answers.
    static func exists(_ machine: UUID) -> Bool {
        var q = query(indexService, machine)
        q[kSecReturnAttributes] = true
        return SecItemCopyMatching(q as CFDictionary, nil) == errSecSuccess
    }

    static func items() -> [FirstBootRules.Item] {
        let q: [CFString: Any] = [kSecClass: kSecClassGenericPassword, kSecAttrService: indexService, kSecUseDataProtectionKeychain: true,
                                  kSecAttrSynchronizable: false, kSecMatchLimit: kSecMatchLimitAll, kSecReturnAttributes: true, kSecReturnData: true]
        var result: CFTypeRef?
        guard SecItemCopyMatching(q as CFDictionary, &result) == errSecSuccess else { return [] }
        return (result as? [[CFString: Any]] ?? []).compactMap { row in
            guard let account = row[kSecAttrAccount] as? String, let id = FirstBootRules.machine(account: account) else { return nil }
            let date = (row[kSecValueData] as? Data).flatMap { String(data: $0, encoding: .utf8) }.flatMap(TimeInterval.init)
                .map(Date.init(timeIntervalSince1970:))
            return FirstBootRules.Item(machine: id, created: date)
        }
    }

    /// At launch: deletes the items of machines that are gone and the ones past their age. `machines` must be the full list.
    static func sweep(machines: Set<UUID>, now: Date = Date()) {
        let gone = FirstBootRules.sweep(items(), machines: machines, now: now)
        for id in gone { delete(id) }
        if !gone.isEmpty { TuxLog.log("firstboot", "swept \(gone.count) saved passwords") }
    }

    /// For the DEBUG drive script and logs: whether the item is there. It never prints the secret.
    static func logPresence(_ machine: UUID, label: String) {
        TuxLog.log("firstboot", "item for \(label): \(exists(machine) ? "present" : "absent")")
    }
}
