// SPDX-License-Identifier: GPL-2.0-or-later
import Foundation

/// One credential of the app's vault, without its password. It belongs to the app, not to a machine.
struct VaultEntry: Codable, Identifiable, Equatable, Hashable {
    /// The Keychain account, not a field of the JSON.
    var id = UUID()
    var title: String
    var user = ""
    var website = ""
    /// Machines may show it to Linux.
    var inLinux = true
    var created = Date()
    var modified = Date()

    private enum CodingKeys: String, CodingKey { case title, user, website, inLinux, created, modified }

    init(id: UUID = UUID(), title: String, user: String = "", website: String = "", inLinux: Bool = true, created: Date = Date(), modified: Date? = nil) {
        (self.id, self.title, self.user, self.website, self.inLinux) = (id, title, user, website, inLinux)
        self.created = created
        self.modified = modified ?? created
    }

    /// A field that is missing or of another type must not hide the entry.
    init(from decoder: Decoder) throws {
        let c = try decoder.container(keyedBy: CodingKeys.self)
        title = (try? c.decode(String.self, forKey: .title)) ?? ""
        user = (try? c.decode(String.self, forKey: .user)) ?? ""
        website = (try? c.decode(String.self, forKey: .website)) ?? ""
        inLinux = (try? c.decode(Bool.self, forKey: .inLinux)) ?? false // unknown: it stays in the app
        created = (try? c.decode(Date.self, forKey: .created)) ?? .distantPast
        modified = (try? c.decode(Date.self, forKey: .modified)) ?? created
    }

    static func read(_ data: Data, id: UUID) -> VaultEntry {
        var e = (try? JSONDecoder().decode(VaultEntry.self, from: data)) ?? VaultEntry(id: id, title: "", inLinux: false, created: .distantPast)
        e.id = id
        return e
    }

    var shownTitle: String { title.isEmpty ? "No Name" : title }
    var subtitle: String { [user, VaultSite(website)?.host ?? website].filter { !$0.isEmpty }.joined(separator: ", ") }
}

/// What only the person and a checked session may read. It never prints itself.
struct VaultSecret: Codable, Equatable, CustomStringConvertible, CustomDebugStringConvertible, CustomReflectable {
    var password = ""
    var notes = ""

    var description: String { "VaultSecret" }
    var debugDescription: String { "VaultSecret" }
    var customMirror: Mirror { Mirror(self, children: []) }
}

/// What a person typed as the website: "github.com", "https://github.com/login", "sftp://nas.local:2222".
struct VaultSite: Equatable {
    var scheme: String
    var host: String
    /// Only when it was typed.
    var port: Int?

    init?(_ text: String) {
        let text = text.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !text.isEmpty, let c = URLComponents(string: text.contains("://") ? text : "https://" + text),
              let scheme = c.scheme?.lowercased(), var host = c.host?.lowercased(), !host.isEmpty, !host.contains(" ") else { return nil }
        if host.hasPrefix("["), host.hasSuffix("]") { host = String(host.dropFirst().dropLast()) }
        (self.scheme, self.host, port) = (scheme, host, c.port)
    }
}

enum VaultRules {
    static let maxLine = 256, maxWebsite = 1024, maxPassword = 4096, maxNotes = 10_000

    enum Problem: Equatable {
        case noTitle, noPassword, tooLong, badCharacter

        var text: String? {
            switch self {
            case .noTitle, .noPassword: return nil // the empty field says it
            case .tooLong: return "One of the fields is too long."
            case .badCharacter: return "The password has a line break or a control character. Linux cannot use it."
            }
        }
    }

    /// One line: control characters become spaces (a paste can bring them), and D-Bus takes no NUL.
    static func line(_ s: String) -> String {
        String(s.unicodeScalars.map { CharacterSet.controlCharacters.union(.newlines).contains($0) ? " " : Character($0) })
            .trimmingCharacters(in: .whitespaces)
    }

    static func cleaned(_ e: VaultEntry) -> VaultEntry {
        var e = e
        (e.title, e.user, e.website) = (line(e.title), line(e.user), line(e.website))
        return e
    }

    static func problem(_ e: VaultEntry, _ s: VaultSecret) -> Problem? {
        let e = cleaned(e)
        if e.title.isEmpty { return .noTitle }
        if s.password.isEmpty { return .noPassword }
        if s.password.unicodeScalars.contains(where: { CharacterSet.controlCharacters.union(.newlines).contains($0) }) { return .badCharacter }
        if [e.title, e.user].contains(where: { $0.utf8.count > maxLine }) || e.website.utf8.count > maxWebsite
            || s.password.utf8.count > maxPassword || s.notes.utf8.count > maxNotes { return .tooLong }
        return nil
    }

    /// Every word is somewhere in the title, the user name or the website.
    static func search(_ list: [VaultEntry], _ text: String) -> [VaultEntry] {
        let words = text.split(whereSeparator: \.isWhitespace).map(String.init)
        return sorted(list).filter { e in
            let hay = [e.title, e.user, e.website].joined(separator: "\n")
            return words.allSatisfy { hay.range(of: $0, options: [.caseInsensitive, .diacriticInsensitive]) != nil }
        }
    }

    static func sorted(_ list: [VaultEntry]) -> [VaultEntry] {
        list.sorted {
            let t = $0.title.localizedStandardCompare($1.title)
            if t != .orderedSame { return t == .orderedAscending }
            let u = $0.user.localizedStandardCompare($1.user)
            return u != .orderedSame ? u == .orderedAscending : $0.id.uuidString < $1.id.uuidString
        }
    }
}
