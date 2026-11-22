// SPDX-License-Identifier: GPL-2.0-or-later
import Foundation

/// Deletes and moves stay inside the folder that owns them.
enum PathGuard {
    enum Failure: Error, Equatable { case outsideRoot(String) }

    /// The path is below the root (not the root), with no `..` left and no link on the way down.
    static func isStrictlyInside(_ url: URL, root: URL) -> Bool {
        let r = root.standardizedFileURL.pathComponents, u = url.standardizedFileURL.pathComponents
        guard u.count > r.count, Array(u.prefix(r.count)) == r, !u.contains("..") else { return false }
        var path = root.standardizedFileURL
        for part in u.dropFirst(r.count) {
            path.appendPathComponent(part)
            if (try? FileManager.default.attributesOfItem(atPath: path.path)[.type] as? FileAttributeType) == .typeSymbolicLink { return false }
        }
        return true
    }

    static func require(_ url: URL, inside root: URL) throws {
        guard isStrictlyInside(url, root: root) else { throw Failure.outsideRoot(url.path) }
    }

    /// Removes `url` only when it is strictly inside `root`.
    static func remove(_ url: URL, inside root: URL) throws {
        try require(url, inside: root)
        if FileManager.default.fileExists(atPath: url.path) { try FileManager.default.removeItem(at: url) }
    }

    static func move(_ from: URL, to: URL, inside root: URL) throws {
        try require(from, inside: root)
        try require(to, inside: root)
        try FileManager.default.moveItem(at: from, to: to)
    }
}

/// Documents/Exports: a new export is written beside the old one and replaces it only when whole.
enum ExportFolder {
    static func paths(for name: String, in exports: URL) -> (final: URL, partial: URL) {
        let base = MachineName.folderName(for: name)
        return (exports.appendingPathComponent(base, isDirectory: true), exports.appendingPathComponent(base + StorageLayout.partialSuffix, isDirectory: true))
    }

    /// `partial` becomes `final`. An older `final` goes aside first and comes back if the swap fails.
    static func publish(partial: URL, final: URL, inside root: URL) throws {
        let fm = FileManager.default
        try PathGuard.require(partial, inside: root)
        try PathGuard.require(final, inside: root)
        guard fm.fileExists(atPath: final.path) else { return try fm.moveItem(at: partial, to: final) }
        let old = root.appendingPathComponent(final.lastPathComponent + ".old-\(UUID().uuidString)", isDirectory: true)
        try PathGuard.move(final, to: old, inside: root)
        do { try fm.moveItem(at: partial, to: final) } catch {
            try? fm.moveItem(at: old, to: final)
            throw error
        }
        try? PathGuard.remove(old, inside: root)
    }
}
