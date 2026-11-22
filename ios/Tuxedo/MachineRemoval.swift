// SPDX-License-Identifier: GPL-2.0-or-later
import Foundation

/// What Remove does with the files. Only `deleteFiles` can destroy a disk, and only a person's choice reaches it.
enum RemoveMode: Equatable { case keepFiles, deleteFiles }

/// Disk images are tens of gigabytes: keep them out of iCloud and computer backups.
enum BackupFlag {
    static func exclude(_ dir: URL) {
        var url = dir
        var values = URLResourceValues()
        values.isExcludedFromBackup = true
        try? url.setResourceValues(values)
    }

    static func isExcluded(_ url: URL) -> Bool {
        (try? url.resourceValues(forKeys: [.isExcludedFromBackupKey]))?.isExcludedFromBackup == true
    }
}

enum MachineRemoval {
    enum Failure: Error, Equatable {
        /// Nothing to keep: the disk is gone.
        case noDisk
        case moveFailed(String)
    }

    static let removedFolder = "Removed Machines"

    static func removedRoot() -> URL {
        FileManager.default.urls(for: .documentDirectory, in: .userDomainMask)[0].appendingPathComponent(removedFolder, isDirectory: true)
    }

    /// A name that is safe as a folder name in Files.
    static func folderName(for name: String) -> String {
        var s = name.replacingOccurrences(of: "/", with: "-").replacingOccurrences(of: ":", with: "-")
        s = s.trimmingCharacters(in: .whitespacesAndNewlines)
        while s.hasPrefix(".") { s.removeFirst() }
        s = String(s.prefix(100)).trimmingCharacters(in: .whitespacesAndNewlines)
        return s.isEmpty ? "Machine" : s
    }

    /// "Work Debian", then "Work Debian 2", "Work Debian 3": a folder that exists is never reused.
    static func uniqueFolder(named name: String, in root: URL, exists: (URL) -> Bool = { FileManager.default.fileExists(atPath: $0.path) }) -> URL {
        let base = folderName(for: name)
        var url = root.appendingPathComponent(base, isDirectory: true)
        var n = 2
        while exists(url) {
            url = root.appendingPathComponent("\(base) \(n)", isDirectory: true)
            n += 1
        }
        return url
    }

    /// Keep Files: disk.img, u-boot.bin and a fresh machine.json go to `removedRoot/<name>`. The picture, the markers and
    /// the temporary files are deleted. Nothing is deleted before the disk is in its new place; a failed move puts every
    /// file back and leaves the machine as it was. The wallet and the list are the caller's.
    @discardableResult
    static func keepFiles(machine: VirtualMachine, from directory: URL, removedRoot: URL,
                          move: (URL, URL) throws -> Void = { try FileManager.default.moveItem(at: $0, to: $1) }) throws -> URL {
        let fm = FileManager.default
        let disk = directory.appendingPathComponent("disk.img")
        guard fm.fileExists(atPath: disk.path) else { throw Failure.noDisk }
        let firmware = directory.appendingPathComponent("u-boot.bin")

        try fm.createDirectory(at: removedRoot, withIntermediateDirectories: true)
        var dest = uniqueFolder(named: machine.name, in: removedRoot)
        while true { // a clash from a second Tuxedo process or a late file: take the next name
            do { try fm.createDirectory(at: dest, withIntermediateDirectories: false); break } catch {
                if fm.fileExists(atPath: dest.path) { dest = uniqueFolder(named: machine.name, in: removedRoot); continue }
                throw Failure.moveFailed(error.localizedDescription)
            }
        }
        let info = dest.appendingPathComponent("machine.json")
        var moved: [(from: URL, to: URL)] = []
        func undo() {
            for step in moved.reversed() { try? fm.moveItem(at: step.to, to: step.from) }
            try? fm.removeItem(at: info)
            if !fm.fileExists(atPath: dest.appendingPathComponent("disk.img").path),
               (try? fm.contentsOfDirectory(atPath: dest.path))?.isEmpty == true { try? fm.removeItem(at: dest) } // ours, and empty
        }
        do {
            try MachineFolder.infoData(machine).write(to: info, options: .atomic)
            if fm.fileExists(atPath: firmware.path) {
                let to = dest.appendingPathComponent("u-boot.bin")
                try move(firmware, to)
                moved.append((firmware, to))
            }
            let to = dest.appendingPathComponent("disk.img")
            try move(disk, to)
            moved.append((disk, to))
        } catch {
            undo()
            throw Failure.moveFailed(error.localizedDescription)
        }
        guard fm.fileExists(atPath: dest.appendingPathComponent("disk.img").path) else { // the move said yes and the disk is not there
            undo()
            throw Failure.noDisk
        }
        clearLeftovers(in: directory)
        BackupFlag.exclude(removedRoot)
        BackupFlag.exclude(dest)
        return dest
    }

    /// The picture, the markers and the temporary files; then the folder if nothing else is in it.
    /// An unknown file keeps its folder: it is not ours to delete.
    static func clearLeftovers(in directory: URL) {
        let fm = FileManager.default
        for name in (try? fm.contentsOfDirectory(atPath: directory.path)) ?? [] {
            let disposable = MachineFolder.disposable.contains(name) || name.hasSuffix(".tmp") || name.hasSuffix(".partial")
            if disposable { try? fm.removeItem(at: directory.appendingPathComponent(name)) }
        }
        if (try? fm.contentsOfDirectory(atPath: directory.path))?.isEmpty == true { try? fm.removeItem(at: directory) }
    }

    /// Delete Files: the folder, disk included. The only call that destroys a disk.
    static func deleteFiles(directory: URL) {
        try? FileManager.default.removeItem(at: directory)
    }
}
