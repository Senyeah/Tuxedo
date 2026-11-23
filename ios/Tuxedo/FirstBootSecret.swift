// SPDX-License-Identifier: GPL-2.0-or-later
import Foundation
import LocalAuthentication
import Security

/// The account password between Create and the first start. The index item lists without a prompt; a listing of the secret item fails (-25308).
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

    /// The password, or nil; a Face ID rule asks (`reason` is the prompt), a context that just passed avoids a second ask.
    static func read(machine: UUID, reason: String, context: LAContext? = nil, silent: Bool = false) -> String? {
        var q = query(service, machine)
        q[kSecReturnData] = true
        q[kSecMatchLimit] = kSecMatchLimitOne
        let ctx = context ?? LAContext()
        if context == nil { // a context that passed already is used as it is
            ctx.localizedReason = reason
            if silent { ctx.interactionNotAllowed = true } // an automatic try never asks
        }
        q[kSecUseAuthenticationContext] = ctx
        var result: CFTypeRef?
        let status = SecItemCopyMatching(q as CFDictionary, &result)
        guard status == errSecSuccess, let data = result as? Data else {
            TuxLog.log("firstboot", "read: keychain status \(status)\(silent ? " (silent)" : "")")
            return nil
        }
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
                                  kSecAttrSynchronizable: false, kSecMatchLimit: kSecMatchLimitAll, kSecReturnAttributes: true]
        var result: CFTypeRef?
        guard SecItemCopyMatching(q as CFDictionary, &result) == errSecSuccess else { return [] }
        return (result as? [[CFString: Any]] ?? []).compactMap { row in
            (row[kSecAttrAccount] as? String).flatMap(FirstBootRules.machine(account:)).map(FirstBootRules.Item.init)
        }
    }

    /// At launch: deletes the items of machines that are gone. `machines` must be the full list.
    static func sweep(machines: Set<UUID>) {
        let gone = FirstBootRules.sweep(items(), machines: machines)
        for id in gone { delete(id) }
        if !gone.isEmpty { TuxLog.log("firstboot", "swept \(gone.count) saved passwords") }
    }

    /// For the DEBUG drive script and logs: whether the item is there. It never prints the secret.
    static func logPresence(_ machine: UUID, label: String) {
        TuxLog.log("firstboot", "item for \(label): \(exists(machine) ? "present" : "absent")")
    }
}
