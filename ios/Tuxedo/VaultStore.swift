// SPDX-License-Identifier: GPL-2.0-or-later
import Foundation
import Security

/// The vault in the Keychain: one item for each entry, in a service of its own, so nothing that a machine does reaches it.
/// The metadata is in kSecAttrGeneric and lists with no secret; kSecValueData has the password and the notes. This device
/// only, while it is unlocked. The items have no Face ID rule for KeychainStore's reason: VaultLock and VaultExposure ask.
enum VaultStore {
    static let service = "nz.jackgreenhill.tuxedo.vault.v1"

    enum Failure: Error, Equatable { case status(OSStatus) }

    #if DEBUG
    /// Made-up entries for screenshots, in place of the Keychain.
    nonisolated(unsafe) static var fixture: [UUID: (VaultEntry, VaultSecret)]?
    #endif

    private static func query(_ id: UUID? = nil) -> [CFString: Any] {
        var q: [CFString: Any] = [kSecClass: kSecClassGenericPassword, kSecAttrService: service, kSecUseDataProtectionKeychain: true,
                                  kSecAttrSynchronizable: false]
        if let id { q[kSecAttrAccount] = id.uuidString.lowercased() }
        return q
    }

    private static func failure(_ status: OSStatus, _ op: String) -> Failure {
        TuxLog.log("vault", "\(op): keychain status \(status)") // never an entry
        return .status(status)
    }

    static func list() throws -> [VaultEntry] {
        #if DEBUG
        if let fixture { return fixture.values.map(\.0) }
        #endif
        var q = query()
        q[kSecMatchLimit] = kSecMatchLimitAll
        q[kSecReturnAttributes] = true
        var result: CFTypeRef?
        let status = SecItemCopyMatching(q as CFDictionary, &result)
        if status == errSecItemNotFound { return [] }
        guard status == errSecSuccess else { throw failure(status, "list") }
        return (result as? [[CFString: Any]] ?? []).compactMap { row in
            (row[kSecAttrAccount] as? String).flatMap(UUID.init(uuidString:)).map { VaultEntry.read(row[kSecAttrGeneric] as? Data ?? Data(), id: $0) }
        }
    }

    static func secret(_ id: UUID) throws -> VaultSecret {
        #if DEBUG
        if let fixture { return fixture[id]?.1 ?? VaultSecret() }
        #endif
        var q = query(id)
        q[kSecReturnData] = true
        q[kSecMatchLimit] = kSecMatchLimitOne
        var result: CFTypeRef?
        let status = SecItemCopyMatching(q as CFDictionary, &result)
        guard status == errSecSuccess, let data = result as? Data else { throw failure(status, "read") }
        guard let secret = try? JSONDecoder().decode(VaultSecret.self, from: data) else { throw failure(errSecDecode, "read") }
        return secret
    }

    static func save(_ entry: VaultEntry, _ secret: VaultSecret) throws {
        #if DEBUG
        if fixture != nil { fixture?[entry.id] = (entry, secret); return }
        #endif
        guard let meta = try? JSONEncoder().encode(entry), let value = try? JSONEncoder().encode(secret) else { throw failure(errSecParam, "save") }
        var status = SecItemUpdate(query(entry.id) as CFDictionary, [kSecAttrGeneric: meta, kSecValueData: value] as CFDictionary)
        if status == errSecItemNotFound {
            var add = query(entry.id)
            add[kSecAttrGeneric] = meta
            add[kSecValueData] = value
            add[kSecAttrAccessible] = kSecAttrAccessibleWhenUnlockedThisDeviceOnly
            status = SecItemAdd(add as CFDictionary, nil)
        }
        guard status == errSecSuccess else { throw failure(status, "save") }
    }

    static func delete(_ id: UUID) throws {
        #if DEBUG
        if fixture != nil { fixture?[id] = nil; return }
        #endif
        let status = SecItemDelete(query(id) as CFDictionary)
        guard status == errSecSuccess || status == errSecItemNotFound else { throw failure(status, "delete") }
    }
}
