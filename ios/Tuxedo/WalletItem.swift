// SPDX-License-Identifier: GPL-2.0-or-later
import Foundation

/// An item that Linux saved in a machine's own wallet, as the app shows it.
struct WalletItem: Identifiable, Equatable, Hashable {
    var id: String
    var label: String
    var attributes: [String: String]

    /// nil for a collection's own record.
    init?(id: String, meta: Data) {
        guard id.hasPrefix("i.") else { return nil }
        let o = (try? JSONSerialization.jsonObject(with: meta)) as? [String: Any] ?? [:]
        self.id = id
        label = o["label"] as? String ?? ""
        attributes = (o["attributes"] as? [String: Any] ?? [:]).compactMapValues { $0 as? String }
    }

    /// Written through KWallet: the folder is in `server`, the key in `user`.
    private var isKWallet: Bool { attributes["type"] != nil && attributes["server"] != nil }
    var folder: String { attributes["server"] ?? "" }
    var key: String { attributes["user"] ?? "" }
    /// In the collection that the vault's items go in, so the two can meet.
    var walletKey: VaultItems.Key? { id.hasPrefix(VaultItems.prefix) && attributes["server"] != nil ? .init(folder: folder, key: key) : nil }

    var title: String {
        if isKWallet, !key.isEmpty { return key }
        return !label.isEmpty ? label : !key.isEmpty ? key : "No Name"
    }

    var subtitle: String {
        if isKWallet { return folder }
        return attributes["server"] ?? attributes["service"] ?? attributes["application"] ?? ""
    }

    enum Value: Equatable, CustomStringConvertible, CustomReflectable {
        case text(String)
        case fields([Field])
        case binary(Int)
        struct Field: Equatable { var name: String, value: String }

        var description: String { "WalletItem.Value" }
        var customMirror: Mirror { Mirror(self, children: []) }
    }

    func value(_ data: Data) -> Value {
        switch attributes["type"] {
        case "base64": return .binary(Data(base64Encoded: data)?.count ?? data.count)
        case "binary": return .binary(data.count)
        case "map":
            guard let map = (try? JSONSerialization.jsonObject(with: data)) as? [String: Any] else { return .binary(data.count) }
            return .fields(map.keys.sorted().map { .init(name: $0, value: map[$0] as? String ?? "") })
        default: return String(data: data, encoding: .utf8).map(Value.text) ?? .binary(data.count)
        }
    }

    /// The vault entry whose place this item holds in its machine: Linux saved over it, or had the same key before.
    func hides(_ entries: [VaultEntry]) -> UUID? {
        if let (entry, _) = VaultItems.parse(id), entries.contains(where: { $0.id == entry }) { return entry }
        guard let walletKey else { return nil }
        return VaultItems.project(entries).first { VaultItems.Key(folder: $0.folder, key: $0.key) == walletKey }?.entry
    }

    static func password(_ value: Value) -> String? {
        switch value {
        case .text(let s): return s
        case .fields(let f): return pick(f, ["password", "pass", "secret"])
        case .binary: return nil
        }
    }

    private static func pick(_ fields: [Value.Field], _ names: [String]) -> String? {
        for name in names { if let f = fields.first(where: { $0.name.lowercased() == name }), !f.value.isEmpty { return f.value } }
        return nil
    }

    /// A new vault entry with this item's values; the person sees it before it is saved. nil: nothing a password field can hold.
    func draft(_ value: Value) -> (VaultEntry, VaultSecret)? {
        guard let password = Self.password(value) else { return nil }
        var e = VaultEntry(title: title)
        if case .fields(let f) = value { e.user = Self.pick(f, ["login", "username", "user"]) ?? "" }
        if let kio = Self.kio(key), isKWallet {
            (e.title, e.website) = (kio.host, kio.website)
        } else if !isKWallet, let server = attributes["server"] {
            (e.title, e.user) = (server, key)
            e.website = attributes["protocol"].map { "\($0)://\(server)" + (attributes["port"].map { ":\($0)" } ?? "") } ?? server
        } else if !isKWallet {
            e.user = attributes["username"] ?? attributes["account"] ?? attributes["user"] ?? ""
        }
        return (e, VaultSecret(password: password))
    }

    /// KIO's key: "https-host:-1-Realm" or "sftp-user@host:2222".
    static func kio(_ key: String) -> (host: String, website: String)? {
        guard let m = key.wholeMatch(of: #/([a-z][a-z0-9+.]*)-(?:[^@]*@)?([^:@/]+):(-?[0-9]+)(?:-.*)?/#), let port = Int(m.3) else { return nil }
        return (String(m.2), "\(m.1)://\(m.2)" + (port > 0 ? ":\(port)" : ""))
    }
}
