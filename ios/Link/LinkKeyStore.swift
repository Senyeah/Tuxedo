// SPDX-License-Identifier: GPL-2.0-or-later
import Foundation
import Security

struct LinkPeer: Equatable {
    let id: String
    let name: String
}

protocol LinkKeyStoring: AnyObject {
    /// This device's ID: a random UUID made once and kept.
    func localDeviceID() -> String
    func save(key: Data, peerID: String, peerName: String)
    func key(peerID: String) -> Data?
    func peers() -> [LinkPeer]
    func forget(peerID: String)
}

final class InMemoryLinkKeyStore: LinkKeyStoring {
    private let lock = NSLock()
    private var id: String?
    private var items: [String: (key: Data, name: String)] = [:]

    func localDeviceID() -> String {
        lock.lock(); defer { lock.unlock() }
        if let id { return id }
        let new = UUID().uuidString
        id = new
        return new
    }

    func save(key: Data, peerID: String, peerName: String) {
        lock.lock(); defer { lock.unlock() }
        items[peerID] = (key, peerName)
    }

    func key(peerID: String) -> Data? {
        lock.lock(); defer { lock.unlock() }
        return items[peerID]?.key
    }

    func peers() -> [LinkPeer] {
        lock.lock(); defer { lock.unlock() }
        return items.map { LinkPeer(id: $0.key, name: $0.value.name) }.sorted { $0.id < $1.id }
    }

    func forget(peerID: String) {
        lock.lock(); defer { lock.unlock() }
        items[peerID] = nil
    }
}

/// Keys in the Keychain: one generic password per peer, account is the peer ID, label is the peer name.
/// This device only, never in iCloud Keychain.
final class KeychainLinkKeyStore: LinkKeyStoring {
    static let defaultService = "tuxedo.screen-link"

    private let service: String
    private let lock = NSLock()

    /// A test passes its own service name.
    init(service: String = KeychainLinkKeyStore.defaultService) {
        self.service = service
    }

    private func base(_ service: String, _ account: String? = nil) -> [CFString: Any] {
        var q: [CFString: Any] = [kSecClass: kSecClassGenericPassword, kSecAttrService: service, kSecAttrSynchronizable: false]
        #if os(iOS)
        q[kSecUseDataProtectionKeychain] = true
        #endif
        if let account { q[kSecAttrAccount] = account }
        return q
    }

    private func read(_ service: String, _ account: String) -> Data? {
        var q = base(service, account)
        q[kSecReturnData] = true
        q[kSecMatchLimit] = kSecMatchLimitOne
        var out: CFTypeRef?
        return SecItemCopyMatching(q as CFDictionary, &out) == errSecSuccess ? out as? Data : nil
    }

    private func write(_ service: String, _ account: String, _ data: Data, label: String?) {
        SecItemDelete(base(service, account) as CFDictionary)
        var q = base(service, account)
        q[kSecValueData] = data
        q[kSecAttrAccessible] = kSecAttrAccessibleAfterFirstUnlockThisDeviceOnly
        if let label { q[kSecAttrLabel] = label }
        let status = SecItemAdd(q as CFDictionary, nil)
        if status != errSecSuccess { NSLog("link keychain write: status %d", status) } // a status code only, never a key
    }

    func localDeviceID() -> String {
        lock.lock(); defer { lock.unlock() }
        let device = service + ".device"
        if let d = read(device, "id"), let s = String(data: d, encoding: .utf8) { return s }
        let new = UUID().uuidString
        write(device, "id", Data(new.utf8), label: nil)
        return new
    }

    func save(key: Data, peerID: String, peerName: String) {
        lock.lock(); defer { lock.unlock() }
        write(service, peerID, key, label: peerName)
    }

    func key(peerID: String) -> Data? {
        lock.lock(); defer { lock.unlock() }
        return read(service, peerID)
    }

    func peers() -> [LinkPeer] {
        lock.lock(); defer { lock.unlock() }
        var q = base(service)
        q[kSecReturnAttributes] = true
        q[kSecMatchLimit] = kSecMatchLimitAll
        var out: CFTypeRef?
        guard SecItemCopyMatching(q as CFDictionary, &out) == errSecSuccess, let rows = out as? [[String: Any]] else { return [] }
        return rows.compactMap { row in
            guard let id = row[kSecAttrAccount as String] as? String else { return nil }
            return LinkPeer(id: id, name: row[kSecAttrLabel as String] as? String ?? "")
        }.sorted { $0.id < $1.id }
    }

    func forget(peerID: String) {
        lock.lock(); defer { lock.unlock() }
        SecItemDelete(base(service, peerID) as CFDictionary)
    }
}
