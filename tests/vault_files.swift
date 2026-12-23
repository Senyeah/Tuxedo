// SPDX-License-Identifier: GPL-2.0-or-later
import Foundation

/// For vault-check.py: entries (JSON on stdin) to the files of `tuxvm --vault DIR`, through the app's own rules.
/// A list of {id, title, user, website, inLinux, modified, password}. Files of entries that are gone are deleted.
@main
struct VaultFiles {
    struct Row: Decodable { var id: UUID, title: String, user: String, website: String, inLinux: Bool, modified: Double, password: String }

    static func main() throws {
        let dir = URL(fileURLWithPath: CommandLine.arguments[1], isDirectory: true)
        let rows = try JSONDecoder().decode([Row].self, from: FileHandle.standardInput.readDataToEndOfFile())
        let entries = rows.map { VaultEntry(id: $0.id, title: $0.title, user: $0.user, website: $0.website, inLinux: $0.inLinux,
                                            created: Date(timeIntervalSince1970: 1_700_000_000), modified: Date(timeIntervalSince1970: $0.modified)) }
        let fm = FileManager.default
        try fm.createDirectory(at: dir, withIntermediateDirectories: true, attributes: [.posixPermissions: 0o700])
        var keep = Set<String>()
        for item in VaultItems.project(entries) {
            guard let i = entries.firstIndex(where: { $0.id == item.entry }) else { continue }
            let meta = item.meta
            var data = withUnsafeBytes(of: UInt32(meta.count).littleEndian) { Data($0) }
            data.append(meta)
            data.append(VaultItems.value(item.form, entries[i], VaultSecret(password: rows[i].password)))
            let file = dir.appendingPathComponent(item.id)
            try data.write(to: file, options: .atomic)
            try fm.setAttributes([.posixPermissions: 0o600], ofItemAtPath: file.path)
            keep.insert(item.id)
        }
        for name in try fm.contentsOfDirectory(atPath: dir.path) where name.hasPrefix("i.") && !keep.contains(name) {
            try fm.removeItem(at: dir.appendingPathComponent(name))
        }
    }
}
