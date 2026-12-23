// SPDX-License-Identifier: GPL-2.0-or-later
import Foundation
import Security

/// A Linux machine's wallet in the iOS Keychain: the store behind host/secrets.c, so items that tux-secrets
/// keeps in the guest (Secret Service and KWallet) are Keychain items of this app.
///
/// - One Keychain service per machine (WalletScope); the account is the guest's item id. kSecAttrGeneric holds the
///   item's metadata (labels, attributes); kSecValueData holds the secret.
/// - This device only, while it is unlocked, and never in iCloud Keychain. The items have no Face ID rule of their
///   own: the session's Face ID gate (SessionGate) is the lock. While it is shut, the store answers "locked" for a
///   secret and still lists the metadata. (An item rule refused even the listing without a new prompt: -25308.)
/// - The share server's threads call in, one call at a time (secrets.c).
/// - The vault (VaultStore) goes along as items that Linux can read and not change.
final class KeychainStore {
    static let shared = KeychainStore()

    private let lock = NSLock()
    private var unlocked = false
    private var vaultShown = false

    /// The machine the guest's wallet is for.
    func attach(_ machine: VirtualMachine) {
        var store = HvSecretStore(ctx: nil, list: storeList, read: storeRead, write: storeWrite, remove: storeRemove)
        tux_vm_secrets(&store, WalletScope.id(machine.id))
    }

    /// The session's check passed, or the wallet locks: in the background, or when the session ends.
    func setUnlocked(_ unlocked: Bool) {
        lock.lock()
        self.unlocked = unlocked
        lock.unlock()
        tux_vm_secrets_set_locked(unlocked ? 0 : 1)
    }

    /// The unlock ends then by itself (AppLock's clock); nil: no limit.
    func setDeadline(_ at: Double?) { tux_vm_secrets_set_deadline(at.map { UInt64($0 * 1e9) } ?? 0) }

    /// The vault's entries beside the machine's items (VaultExposure says when). Before setUnlocked(true): a guest with
    /// older Additions reads the list only then.
    func setVault(_ shown: Bool) {
        lock.lock()
        vaultShown = shown
        lock.unlock()
        var store = HvSecretStore(ctx: nil, list: vaultList, read: vaultRead, write: nil, remove: nil)
        if shown { tux_vm_secrets_vault(&store) } else { tux_vm_secrets_vault(nil) }
    }

    /// 1Password's system unlock may be approved (VaultExposure). The host also needs the vault shown and unlocked.
    func setApproves1Password(_ on: Bool) { tux_vm_secrets_set_approves(on ? 1 : 0) }

    /// An entry or a machine's item changed in the app: a running guest looks again.
    static func changed() { tux_vm_secrets_changed() }

    private var mayShowVault: Bool {
        lock.lock()
        defer { lock.unlock() }
        return unlocked && vaultShown
    }

    private var isLocked: Bool {
        lock.lock()
        defer { lock.unlock() }
        return !unlocked
    }

    /// A deleted machine's items go with it.
    static func removeAll(machine: UUID) {
        FirstBootSecret.delete(machine)
        let status = SecItemDelete([kSecClass: kSecClassGenericPassword, kSecAttrService: WalletScope.service(machine),
                                    kSecUseDataProtectionKeychain: true] as CFDictionary)
        if status != errSecSuccess && status != errSecItemNotFound { TuxLog.log("wallet", "remove all: \(status)") }
    }

    private func base(_ scope: String, _ id: String? = nil) -> [CFString: Any] {
        var q: [CFString: Any] = [kSecClass: kSecClassGenericPassword, kSecAttrService: WalletScope.servicePrefix + scope,
                                  kSecUseDataProtectionKeychain: true, kSecAttrSynchronizable: false]
        if let id { q[kSecAttrAccount] = id }
        return q
    }

    private static func code(_ status: OSStatus, _ op: String) -> Int32 {
        switch status {
        case errSecSuccess: return Int32(HV_SECRET_OK)
        case errSecItemNotFound: return Int32(HV_SECRET_NOT_FOUND)
        default:
            TuxLog.log("wallet", "\(op): keychain status \(status)") // a status code only, never an item
            // The phone's own lock (protected data unavailable) reads as locked.
            return status == errSecInteractionNotAllowed ? Int32(HV_SECRET_LOCKED) : Int32(HV_SECRET_FAILED)
        }
    }

    fileprivate func list(_ scope: String, _ each: (String, Data) -> Void) -> Int32 {
        var q = base(scope)
        q[kSecMatchLimit] = kSecMatchLimitAll
        q[kSecReturnAttributes] = true
        var result: CFTypeRef?
        let status = SecItemCopyMatching(q as CFDictionary, &result)
        guard status == errSecSuccess else { return Self.code(status, "list") }
        for item in result as? [[CFString: Any]] ?? [] {
            guard let id = item[kSecAttrAccount] as? String else { continue }
            each(id, item[kSecAttrGeneric] as? Data ?? Data())
        }
        return Int32(HV_SECRET_OK)
    }

    /// The vault as this machine's items; none that the machine has under the same folder and key.
    fileprivate func listVault(_ scope: String, _ each: (String, Data) -> Void) -> Int32 {
        guard mayShowVault else { return Int32(HV_SECRET_LOCKED) }
        guard let entries = try? VaultStore.list() else { return Int32(HV_SECRET_FAILED) }
        var own = Set<VaultItems.Key>()
        _ = list(scope) { id, meta in if let key = WalletItem(id: id, meta: meta)?.walletKey { own.insert(key) } }
        for item in VaultItems.project(entries, own: own) { each(item.id, item.meta) }
        return Int32(HV_SECRET_OK)
    }

    fileprivate func readVault(_ id: String) -> (Int32, Data?) {
        guard mayShowVault else { return (Int32(HV_SECRET_LOCKED), nil) }
        guard let (entryID, form) = VaultItems.parse(id), let entry = try? VaultStore.list().first(where: { $0.id == entryID && $0.inLinux }) else {
            return (Int32(HV_SECRET_NOT_FOUND), nil)
        }
        guard let secret = try? VaultStore.secret(entryID) else { return (Int32(HV_SECRET_FAILED), nil) }
        return (Int32(HV_SECRET_OK), VaultItems.value(form, entry, secret))
    }

    // MARK: For the app's screens, which ask for Face ID themselves (VaultLock)

    #if DEBUG
    /// Made-up items for screenshots, in place of every machine's own.
    nonisolated(unsafe) static var fixture: [(id: String, meta: Data, value: Data)]?
    #endif

    static func items(of machine: UUID) -> [WalletItem]? {
        #if DEBUG
        if let fixture { return fixture.compactMap { WalletItem(id: $0.id, meta: $0.meta) } }
        #endif
        var out: [WalletItem] = []
        let code = shared.list(WalletScope.id(machine)) { id, meta in if let item = WalletItem(id: id, meta: meta) { out.append(item) } }
        return code == Int32(HV_SECRET_OK) || code == Int32(HV_SECRET_NOT_FOUND) ? out : nil
    }

    static func data(of machine: UUID, item: String) -> Data? {
        #if DEBUG
        if let fixture { return fixture.first { $0.id == item }?.value }
        #endif
        return shared.fetch(WalletScope.id(machine), item).1
    }

    static func removeItem(_ item: String, of machine: UUID) -> Bool {
        let ok = SecItemDelete(shared.base(WalletScope.id(machine), item) as CFDictionary) == errSecSuccess
        if ok { changed() }
        return ok
    }

    fileprivate func read(_ scope: String, _ id: String) -> (Int32, Data?) {
        guard !isLocked else { return (Int32(HV_SECRET_LOCKED), nil) }
        return fetch(scope, id)
    }

    private func fetch(_ scope: String, _ id: String) -> (Int32, Data?) {
        var q = base(scope, id)
        q[kSecReturnData] = true
        q[kSecMatchLimit] = kSecMatchLimitOne
        var result: CFTypeRef?
        let status = SecItemCopyMatching(q as CFDictionary, &result)
        return (Self.code(status, "read"), result as? Data)
    }

    fileprivate func write(_ scope: String, _ id: String, meta: Data, secret: Data) -> Int32 {
        guard !isLocked else { return Int32(HV_SECRET_LOCKED) }
        let status = SecItemUpdate(base(scope, id) as CFDictionary, [kSecAttrGeneric: meta, kSecValueData: secret] as CFDictionary)
        guard status == errSecItemNotFound else { return Self.code(status, "update") }
        var add = base(scope, id)
        add[kSecAttrGeneric] = meta
        add[kSecValueData] = secret
        add[kSecAttrAccessible] = kSecAttrAccessibleWhenUnlockedThisDeviceOnly
        return Self.code(SecItemAdd(add as CFDictionary, nil), "add")
    }

    fileprivate func remove(_ scope: String, _ id: String) -> Int32 {
        guard !isLocked else { return Int32(HV_SECRET_LOCKED) }
        return Self.code(SecItemDelete(base(scope, id) as CFDictionary), "remove")
    }
}

// The C side's calls (secrets.h). Strings and buffers are only valid during the call.

private let storeList: @convention(c) (UnsafeMutableRawPointer?, UnsafePointer<CChar>?, HvSecretItemFn?, UnsafeMutableRawPointer?) -> Int32 = { _, scope, fn, arg in
    guard let scope, let fn else { return Int32(HV_SECRET_FAILED) }
    return KeychainStore.shared.list(String(cString: scope)) { id, meta in
        id.withCString { cid in meta.withUnsafeBytes { fn(arg, cid, $0.baseAddress, meta.count) } }
    }
}

private let storeRead: @convention(c) (UnsafeMutableRawPointer?, UnsafePointer<CChar>?, UnsafePointer<CChar>?,
                                       UnsafeMutablePointer<UnsafeMutableRawPointer?>?, UnsafeMutablePointer<Int>?) -> Int32 = { _, scope, id, out, len in
    guard let scope, let id else { return Int32(HV_SECRET_FAILED) }
    return give(KeychainStore.shared.read(String(cString: scope), String(cString: id)), out, len)
}

private let vaultList: @convention(c) (UnsafeMutableRawPointer?, UnsafePointer<CChar>?, HvSecretItemFn?, UnsafeMutableRawPointer?) -> Int32 = { _, scope, fn, arg in
    guard let scope, let fn else { return Int32(HV_SECRET_FAILED) }
    return KeychainStore.shared.listVault(String(cString: scope)) { id, meta in
        id.withCString { cid in meta.withUnsafeBytes { fn(arg, cid, $0.baseAddress, meta.count) } }
    }
}

private let vaultRead: @convention(c) (UnsafeMutableRawPointer?, UnsafePointer<CChar>?, UnsafePointer<CChar>?,
                                       UnsafeMutablePointer<UnsafeMutableRawPointer?>?, UnsafeMutablePointer<Int>?) -> Int32 = { _, _, id, out, len in
    guard let id else { return Int32(HV_SECRET_FAILED) }
    return give(KeychainStore.shared.readVault(String(cString: id)), out, len)
}

/// A malloc'd copy for the C side.
private func give(_ answer: (code: Int32, data: Data?), _ out: UnsafeMutablePointer<UnsafeMutableRawPointer?>?, _ len: UnsafeMutablePointer<Int>?) -> Int32 {
    guard let out, let len else { return Int32(HV_SECRET_FAILED) }
    let (code, data) = answer
    guard code == Int32(HV_SECRET_OK), let data else { return code == Int32(HV_SECRET_OK) ? Int32(HV_SECRET_FAILED) : code }
    guard let copy = malloc(max(data.count, 1)) else { return Int32(HV_SECRET_FAILED) }
    data.withUnsafeBytes { if let p = $0.baseAddress { memcpy(copy, p, data.count) } }
    out.pointee = copy
    len.pointee = data.count
    return code
}

private let storeWrite: @convention(c) (UnsafeMutableRawPointer?, UnsafePointer<CChar>?, UnsafePointer<CChar>?, UnsafeRawPointer?, Int,
                                        UnsafeRawPointer?, Int) -> Int32 = { _, scope, id, meta, metaLen, secret, len in
    guard let scope, let id else { return Int32(HV_SECRET_FAILED) }
    let m = meta.map { Data(bytes: $0, count: metaLen) } ?? Data()
    let s = secret.map { Data(bytes: $0, count: len) } ?? Data()
    return KeychainStore.shared.write(String(cString: scope), String(cString: id), meta: m, secret: s)
}

private let storeRemove: @convention(c) (UnsafeMutableRawPointer?, UnsafePointer<CChar>?, UnsafePointer<CChar>?) -> Int32 = { _, scope, id in
    guard let scope, let id else { return Int32(HV_SECRET_FAILED) }
    return KeychainStore.shared.remove(String(cString: scope), String(cString: id))
}
