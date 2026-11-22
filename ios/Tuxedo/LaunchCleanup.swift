// SPDX-License-Identifier: GPL-2.0-or-later
import Foundation

/// What the installing marker says about the job that made the folder.
enum JobMarker {
    static func duplicate(of source: UUID) -> String { "duplicate:\(source.uuidString)" }

    static func duplicateSource(_ text: String) -> UUID? {
        let t = text.trimmingCharacters(in: .whitespacesAndNewlines)
        return t.hasPrefix("duplicate:") ? UUID(uuidString: String(t.dropFirst("duplicate:".count))) : nil
    }
}

/// What is true of a machine folder that the list does not name.
struct FolderFacts: Equatable {
    var installing: Bool
    var installed: Bool
    /// Allocated bytes of disk.img (0 when there is none).
    var diskBytes: Int64
    /// installed marker, readable machine.json, disk and firmware, and no installing marker.
    var recoverable: Bool
    /// The installing marker names a duplicate, and its source machine's disk is there.
    var isDuplicate: Bool
    var sourcePresent: Bool
}

enum FolderFate: Equatable { case recover, remove, keep }

enum LaunchCleanup {
    /// A disk below this is not worth keeping.
    static let trivialBytes: Int64 = 1 << 20

    /// Removes only a cut job with no real disk, or a duplicate that can be made again; keeps the rest.
    static func decide(_ f: FolderFacts) -> FolderFate {
        if f.recoverable { return .recover }
        guard f.installing, !f.installed else { return .keep }
        if f.diskBytes < trivialBytes { return .remove }
        return f.isDuplicate && f.sourcePresent ? .remove : .keep
    }
}

extension MachineList {
    enum Leftover { case recover(VirtualMachine), remove, keep }

    /// What the facts of an unlisted folder say (LaunchCleanup decides).
    static func facts(id: UUID, folder: URL, defaultRAMMB: Int) -> (FolderFacts, VirtualMachine?) {
        let fm = FileManager.default
        func has(_ name: String) -> Bool { fm.fileExists(atPath: folder.appendingPathComponent(name).path) }
        let disk = folder.appendingPathComponent("disk.img")
        let allocated = ((try? disk.resourceValues(forKeys: [.totalFileAllocatedSizeKey]))?.totalFileAllocatedSize).map(Int64.init) ?? 0
        let note = (try? String(contentsOf: folder.appendingPathComponent(MachinePaths.installingMarker), encoding: .utf8)) ?? ""
        let source = JobMarker.duplicateSource(note)
        let sourcePresent = source.map { fm.fileExists(atPath: folder.deletingLastPathComponent().appendingPathComponent($0.uuidString).appendingPathComponent("disk.img").path) } ?? false
        let machine = recover(id: id, folder: folder, defaultRAMMB: defaultRAMMB)
        return (FolderFacts(installing: has(MachinePaths.installingMarker), installed: has(MachinePaths.installedMarker), diskBytes: allocated,
                            recoverable: machine != nil, isDuplicate: source != nil, sourcePresent: sourcePresent), machine)
    }

    /// What to do with a machine folder that the list does not name (LaunchCleanup.decide).
    static func leftover(id: UUID, folder: URL, defaultRAMMB: Int) -> Leftover {
        let (facts, machine) = facts(id: id, folder: folder, defaultRAMMB: defaultRAMMB)
        switch LaunchCleanup.decide(facts) {
        case .recover: return machine.map(Leftover.recover) ?? .keep
        case .remove: return .remove
        case .keep: return .keep
        }
    }

}
