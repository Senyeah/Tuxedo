// SPDX-License-Identifier: GPL-2.0-or-later
import Foundation

/// A cancel request that a worker thread reads.
final class CancelFlag: @unchecked Sendable {
    private let lock = NSLock()
    private var value = false
    var isSet: Bool { lock.lock(); defer { lock.unlock() }; return value }
    func set() { lock.lock(); value = true; lock.unlock() }
    func reset() { lock.lock(); value = false; lock.unlock() }
}

/// Duplicate: a copy of a machine's files under a new id. FileManager.copyItem clones on APFS, so the copy shares
/// disk space with the original and grows as the two differ.
enum MachineDuplicate {
    /// "A copy needs at least 1 GB."
    static let leastFreeBytes: Int64 = 1 << 30

    enum Failure: Error, Equatable {
        case lowSpace(free: Int64)
        case emptyName
        case noDisk
        case copyFailed(String)
        case cancelled
    }

    /// "Work Debian Copy", then "Work Debian Copy 2".
    static func defaultName(of name: String, existing: [String]) -> String {
        let base = name.trimmingCharacters(in: .whitespacesAndNewlines) + " Copy"
        guard existing.contains(base) else { return base }
        var n = 2
        while existing.contains("\(base) \(n)") { n += 1 }
        return "\(base) \(n)"
    }

    /// What the copy keeps of the record. A new id and name; no last use, report, issue or wallet (the wallet is Keychain
    /// items, which no copy reaches). Settings and folders copy as they are.
    static func record(of source: VirtualMachine, name: String) -> VirtualMachine {
        var copy = source
        copy.id = UUID()
        copy.name = name
        copy.added = Date()
        copy.lastUsed = nil
        copy.additionsReport = nil
        copy.issue = nil
        copy.install = nil
        return copy
    }

    /// Makes `root/<new id>` and returns the new record, which the caller lists. A copy that fails or is cancelled
    /// leaves nothing: its folder (made here, with an "installing" marker so a crash is cleaned at the next launch) goes.
    /// `free`: free storage in bytes; 0 or less means unknown.
    static func run(source: VirtualMachine, from sourceDirectory: URL, newName: String, root: URL, free: Int64,
                    cancelled: () -> Bool = { false },
                    copy: (URL, URL) throws -> Void = { try FileManager.default.copyItem(at: $0, to: $1) }) throws -> VirtualMachine {
        let fm = FileManager.default
        let name = newName.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !name.isEmpty else { throw Failure.emptyName }
        if free > 0 && free < leastFreeBytes { throw Failure.lowSpace(free: free) }
        let disk = sourceDirectory.appendingPathComponent("disk.img")
        guard fm.fileExists(atPath: disk.path) else { throw Failure.noDisk }

        let machine = record(of: source, name: name)
        let dir = root.appendingPathComponent(machine.id.uuidString, isDirectory: true)
        do {
            try fm.createDirectory(at: dir, withIntermediateDirectories: true)
        } catch { throw Failure.copyFailed(error.localizedDescription) }
        do {
            try Data().write(to: dir.appendingPathComponent(MachinePaths.installingMarker))
            if cancelled() { throw Failure.cancelled }
            let firmware = sourceDirectory.appendingPathComponent("u-boot.bin")
            if fm.fileExists(atPath: firmware.path) { try copy(firmware, dir.appendingPathComponent("u-boot.bin")) }
            if cancelled() { throw Failure.cancelled }
            try copy(disk, dir.appendingPathComponent("disk.img"))
            if cancelled() { throw Failure.cancelled }
            try MachineFolder.writeIdentity(of: machine, in: dir)
            try? fm.removeItem(at: dir.appendingPathComponent(MachinePaths.installingMarker))
        } catch {
            try? fm.removeItem(at: dir) // our own new folder: never the source's
            if let failure = error as? Failure { throw failure }
            throw Failure.copyFailed(error.localizedDescription)
        }
        return machine
    }
}
