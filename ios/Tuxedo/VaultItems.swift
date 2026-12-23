// SPDX-License-Identifier: GPL-2.0-or-later
import Foundation

/// A vault entry as the wallet items that Linux programs look for (docs/vault.md). They are ordinary items of the
/// `login` collection, KWallet's kdewallet, so older Tuxedo Additions show them too.
struct VaultItem: Equatable {
    /// The forms of one entry. The raw value is a digit of the item's id.
    enum Form: Character, CaseIterable {
        /// KWallet's Passwords folder, the title as the key.
        case password = "4"
        /// Server, user and protocol, as git-credential-libsecret looks for them.
        case network = "a"
        /// KIO's map (kpasswdserver), for an address without and with the user.
        case kio = "b", kioUser = "c"
    }

    var id: String
    var entry: UUID
    var form: Form
    var label: String
    var attributes: [String: String]
    var created: Date
    var modified: Date

    /// KWallet's folder and key.
    var folder: String { attributes["server"] ?? "" }
    var key: String { attributes["user"] ?? "" }

    /// The metadata as the guest stores its own items; `shared` tells it that the vault has it.
    var meta: Data {
        let o: [String: Any] = ["label": label, "attributes": attributes, "content_type": "text/plain", "shared": true,
                                "created": Int(created.timeIntervalSince1970), "modified": Int(modified.timeIntervalSince1970)]
        return (try? JSONSerialization.data(withJSONObject: o, options: [.sortedKeys, .withoutEscapingSlashes])) ?? Data("{}".utf8)
    }
}

enum VaultItems {
    static let folder = "Passwords"
    static let prefix = "i.login."
    /// KIO keeps these with no realm. Its http key holds the realm that the server names, which a person does not know.
    static let kioSchemes: Set<String> = ["sftp", "smb", "ftp"]

    static func id(_ entry: UUID, _ form: VaultItem.Form) -> String {
        var hex = Array(entry.uuidString.lowercased().filter { $0 != "-" })
        hex[12] = form.rawValue // the UUID's version digit, always 4
        return prefix + String(hex)
    }

    /// The entry and the form of an id; an id of the guest's own can parse too, so the entry must exist.
    static func parse(_ id: String) -> (entry: UUID, form: VaultItem.Form)? {
        guard id.hasPrefix(prefix) else { return nil }
        var hex = Array(id.dropFirst(prefix.count))
        guard hex.count == 32, let form = VaultItem.Form(rawValue: hex[12]) else { return nil }
        hex[12] = "4"
        for at in [20, 16, 12, 8] { hex.insert("-", at: at) }
        return UUID(uuidString: String(hex)).map { ($0, form) }
    }

    /// KWallet has one entry for each key: the oldest keeps the plain title, so a new entry breaks no script.
    static func names(_ entries: [VaultEntry]) -> [UUID: String] {
        var taken = Set<String>(), out: [UUID: String] = [:]
        for e in byAge(entries) {
            var name = e.title
            if taken.contains(name), !e.user.isEmpty { name = "\(e.title) (\(e.user))" }
            let base = name
            var n = 2
            while taken.contains(name) { name = "\(base) \(n)"; n += 1 }
            taken.insert(name)
            out[e.id] = name
        }
        return out
    }

    private static func byAge(_ entries: [VaultEntry]) -> [VaultEntry] {
        entries.sorted { ($0.created, $0.id.uuidString) < ($1.created, $1.id.uuidString) }
    }

    struct Key: Hashable { var folder: String, key: String }

    /// The items Linux gets. `own` is what the machine has already: its item keeps the place.
    static func project(_ entries: [VaultEntry], own: Set<Key> = []) -> [VaultItem] {
        let shared = byAge(entries.filter { $0.inLinux && !$0.title.isEmpty })
        let names = names(shared)
        var taken = own, out: [VaultItem] = []
        func add(_ e: VaultEntry, _ form: VaultItem.Form, _ attributes: [String: String]) {
            let item = VaultItem(id: id(e.id, form), entry: e.id, form: form, label: e.user.isEmpty ? e.title : "\(e.title) (\(e.user))",
                                 attributes: attributes, created: e.created, modified: e.modified)
            if taken.insert(Key(folder: item.folder, key: item.key)).inserted { out.append(item) }
        }
        for e in shared { add(e, .password, ["server": folder, "user": names[e.id] ?? e.title, "type": "plaintext"]) }
        for e in shared {
            guard let site = VaultSite(e.website) else { continue }
            if kioSchemes.contains(site.scheme) {
                let tail = "\(site.host):\(site.port ?? -1)" // QUrl::port() is -1 for none, and KIO writes it
                add(e, .kio, ["server": folder, "user": "\(site.scheme)-\(tail)", "type": "map"])
                if !e.user.isEmpty { add(e, .kioUser, ["server": folder, "user": "\(site.scheme)-\(e.user)@\(tail)", "type": "map"]) }
            } else if !e.user.isEmpty {
                var a = ["server": site.host, "user": e.user, "protocol": site.scheme, "xdg:schema": "org.git.Password"]
                if let port = site.port { a["port"] = "\(port)" }
                add(e, .network, a)
            }
        }
        return out
    }

    static func value(_ form: VaultItem.Form, _ e: VaultEntry, _ secret: VaultSecret) -> Data {
        switch form {
        case .password, .network: return Data(secret.password.utf8)
        case .kio, .kioUser:
            return (try? JSONSerialization.data(withJSONObject: ["login": e.user, "password": secret.password], options: [.sortedKeys, .withoutEscapingSlashes])) ?? Data()
        }
    }
}
