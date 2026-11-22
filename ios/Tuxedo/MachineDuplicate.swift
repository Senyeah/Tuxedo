// SPDX-License-Identifier: GPL-2.0-or-later
import Foundation

/// A cancel request that a worker thread reads.
final class JobCancel: @unchecked Sendable {
    private let lock = NSLock()
    private var value = false
    var isSet: Bool { lock.lock(); defer { lock.unlock() }; return value }
    func set() { lock.lock(); value = true; lock.unlock() }
    func reset() { lock.lock(); value = false; lock.unlock() }
}

/// Duplicate: files cloned on APFS under a new id.
enum MachineDuplicate {
    /// "A copy needs at least 1 GB."
    static let leastFreeBytes: Int64 = 1 << 30

    enum Failure: Error, Equatable {
        case lowSpace(free: Int64)
        case invalidName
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

    /// A new id and name; no last use, report or issue.
    static func record(of source: VirtualMachine, name: String) -> VirtualMachine {
        var copy = source
        copy.id = UUID()
        copy.name = name
        copy.added = Date()
        copy.lastUsed = nil
        copy.additionsReport = nil
        copy.issue = nil
        copy.install = nil
        copy.firstStart = nil // its Keychain item belongs to the source
        return copy
    }

    /// Makes `root/<new id>`; a failed or cancelled copy leaves nothing.
    static func run(source: VirtualMachine, from sourceDirectory: URL, newName: String, root: URL, free: Int64, newID: UUID = UUID(),
                    cancelled: () -> Bool = { false },
                    copy: (URL, URL) throws -> Void = { try FileManager.default.copyItem(at: $0, to: $1) }) throws -> VirtualMachine {
        let fm = FileManager.default
        let name = newName.trimmingCharacters(in: .whitespacesAndNewlines)
        guard MachineName.problem(name) == nil else { throw Failure.invalidName }
        if free > 0 && free < leastFreeBytes { throw Failure.lowSpace(free: free) }
        let disk = sourceDirectory.appendingPathComponent("disk.img")
        guard fm.fileExists(atPath: disk.path) else { throw Failure.noDisk }

        var machine = record(of: source, name: name)
        machine.id = newID
        let dir = root.appendingPathComponent(machine.id.uuidString, isDirectory: true)
        do {
            try fm.createDirectory(at: dir, withIntermediateDirectories: true)
        } catch { throw Failure.copyFailed(error.localizedDescription) }
        do {
            try Data(JobMarker.duplicate(of: source.id).utf8).write(to: dir.appendingPathComponent(MachinePaths.installingMarker))
            if cancelled() { throw Failure.cancelled }
            let firmware = sourceDirectory.appendingPathComponent("u-boot.bin")
            if fm.fileExists(atPath: firmware.path) { try copy(firmware, dir.appendingPathComponent("u-boot.bin")) }
            if cancelled() { throw Failure.cancelled }
            try copy(disk, dir.appendingPathComponent("disk.img"))
            if cancelled() { throw Failure.cancelled }
            try MachineFolder.writeIdentity(of: machine, in: dir)
            try? fm.removeItem(at: dir.appendingPathComponent(MachinePaths.installingMarker))
        } catch {
            try? PathGuard.remove(dir, inside: root) // our own new folder: never the source's
            if let failure = error as? Failure { throw failure }
            throw Failure.copyFailed(error.localizedDescription)
        }
        return machine
    }
}
