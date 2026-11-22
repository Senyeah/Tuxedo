// SPDX-License-Identifier: GPL-2.0-or-later
import Foundation

// Remove: Keep Files moves disk.img, u-boot.bin and machine.json to Removed Machines/<name> and deletes the picture, the
// markers and the temporary files; a failed move puts everything back; a name clash takes a number; nothing but Delete
// Files destroys a disk. Pure Foundation, on temporary folders.
@main
struct MachineRemovalTests {
    static var failures = 0

    static func check(_ what: String, _ ok: Bool) {
        if !ok {
            print("FAIL \(what)")
            failures += 1
        }
    }

    static let fm = FileManager.default

    struct Fixture {
        let base: URL
        var machines: URL { base.appendingPathComponent("Machines") }
        var removed: URL { base.appendingPathComponent("Removed Machines") }
    }

    static func fixture() throws -> Fixture {
        let base = fm.temporaryDirectory.appendingPathComponent("machine-removal-\(UUID().uuidString)")
        try fm.createDirectory(at: base.appendingPathComponent("Machines"), withIntermediateDirectories: true)
        return Fixture(base: base)
    }

    /// A machine folder as the app leaves one, with a disk of recognisable bytes.
    static func machineFolder(_ f: Fixture, name: String, disk: String, extra: [String: String] = [:]) throws -> (VirtualMachine, URL) {
        var m = VirtualMachine(name: name, ramMB: 4096, diskBytes: Int64(disk.utf8.count))
        m.cpus = 3
        m.touchInput = true
        m.osName = "Debian 13"
        let dir = f.machines.appendingPathComponent(m.id.uuidString)
        try fm.createDirectory(at: dir, withIntermediateDirectories: true)
        var files = ["disk.img": disk, "u-boot.bin": "firmware", "installed": "Debian 13\n", "preview.jpg": "jpeg", "ram.tmp": "ram", "machine.json": "{}"]
        for (k, v) in extra { files[k] = v }
        for (k, v) in files { try v.write(to: dir.appendingPathComponent(k), atomically: true, encoding: .utf8) }
        return (m, dir)
    }

    static func read(_ url: URL) -> String? { try? String(contentsOf: url, encoding: .utf8) }

    static func main() throws {
        try keep()
        try clashes()
        try failures_()
        try deletes()
        names()
        if failures > 0 { exit(1) }
        print("machine removal: ok")
    }

    static func keep() throws {
        let f = try fixture()
        defer { try? fm.removeItem(at: f.base) }
        let (m, dir) = try machineFolder(f, name: "Work Debian", disk: "DISK-BYTES-1234")
        let dest = try MachineRemoval.keepFiles(machine: m, from: dir, removedRoot: f.removed)
        check("the folder is named for the machine", dest == f.removed.appendingPathComponent("Work Debian"))
        check("the disk moved, its bytes intact", read(dest.appendingPathComponent("disk.img")) == "DISK-BYTES-1234")
        check("the firmware moved", read(dest.appendingPathComponent("u-boot.bin")) == "firmware")
        check("machine.json is new and in format 2", MachineFolder.info(dest)?.name == "Work Debian" && MachineFolder.info(dest)?.format == 2
              && MachineFolder.info(dest)?.cpus == 3 && MachineFolder.info(dest)?.touchInput == true)
        check("only those three files are kept", Set((try? fm.contentsOfDirectory(atPath: dest.path)) ?? []) == ["disk.img", "u-boot.bin", "machine.json"])
        check("the machine folder is gone with the picture, markers and temporary files", !fm.fileExists(atPath: dir.path))
        check("the kept folder can be added back", MachineFolder.read(dest) != .failure(.unreadable) && Set(MachineFolder.required).isSubset(of: Set((try? fm.contentsOfDirectory(atPath: dest.path)) ?? [])))
        // the storage report reads the result as a kept machine
        var unreadable = false
        let docs = StorageWalk.tree(f.base, unreadable: &unreadable)
        var input = StorageInput(machinesURL: f.machines, documentsURL: f.base)
        input.documents = docs
        let report = StorageReports.make(input)
        check("the storage report lists it as a kept machine", report.kept.count == 1 && report.kept[0].name == "Work Debian" && report.kept[0].url.standardizedFileURL == dest.standardizedFileURL && report.kept[0].bytes > 0)
        check("and in the folder the report names", dest.deletingLastPathComponent().lastPathComponent == StorageLayout.removedMachinesFolder)
        check("backup flag on the kept folder", BackupFlag.isExcluded(dest))
        check("backup flag on Removed Machines", BackupFlag.isExcluded(f.removed))
    }

    static func clashes() throws {
        let f = try fixture()
        defer { try? fm.removeItem(at: f.base) }
        let (a, dirA) = try machineFolder(f, name: "Work Debian", disk: "FIRST")
        let first = try MachineRemoval.keepFiles(machine: a, from: dirA, removedRoot: f.removed)
        let (b, dirB) = try machineFolder(f, name: "Work Debian", disk: "SECOND")
        let second = try MachineRemoval.keepFiles(machine: b, from: dirB, removedRoot: f.removed)
        check("a second machine of the same name takes a number", second.lastPathComponent == "Work Debian 2" && first.lastPathComponent == "Work Debian")
        check("the first is untouched", read(first.appendingPathComponent("disk.img")) == "FIRST" && MachineFolder.info(first)?.name == "Work Debian")
        check("the second has its own disk", read(second.appendingPathComponent("disk.img")) == "SECOND")
        let (c, dirC) = try machineFolder(f, name: "Work Debian", disk: "THIRD")
        check("a third takes the next number", try MachineRemoval.keepFiles(machine: c, from: dirC, removedRoot: f.removed).lastPathComponent == "Work Debian 3")
        // a folder the person made there is not reused
        try fm.createDirectory(at: f.removed.appendingPathComponent("Mine"), withIntermediateDirectories: true)
        try "personal".write(to: f.removed.appendingPathComponent("Mine/notes.txt"), atomically: true, encoding: .utf8)
        let (d, dirD) = try machineFolder(f, name: "Mine", disk: "DISK-D")
        let mine = try MachineRemoval.keepFiles(machine: d, from: dirD, removedRoot: f.removed)
        check("a folder that is there is not reused", mine.lastPathComponent == "Mine 2" && read(f.removed.appendingPathComponent("Mine/notes.txt")) == "personal"
              && !fm.fileExists(atPath: f.removed.appendingPathComponent("Mine/disk.img").path))
        // a file with the name
        try "a file".write(to: f.removed.appendingPathComponent("Plain"), atomically: true, encoding: .utf8)
        let (e, dirE) = try machineFolder(f, name: "Plain", disk: "DISK-E")
        check("a file of that name is not replaced", try MachineRemoval.keepFiles(machine: e, from: dirE, removedRoot: f.removed).lastPathComponent == "Plain 2" && read(f.removed.appendingPathComponent("Plain")) == "a file")
    }

    static func failures_() throws {
        // the disk move fails: everything goes back
        var f = try fixture()
        defer { try? fm.removeItem(at: f.base) }
        var (m, dir) = try machineFolder(f, name: "Fails", disk: "KEEP-ME")
        struct Boom: Error {}
        func realMove(_ a: URL, _ b: URL) throws { try fm.moveItem(at: a, to: b) }
        do {
            _ = try MachineRemoval.keepFiles(machine: m, from: dir, removedRoot: f.removed) { from, to in
                if from.lastPathComponent == "disk.img" { throw Boom() }
                try realMove(from, to)
            }
            check("a failed disk move throws", false)
        } catch let e as MachineRemoval.Failure {
            check("it throws moveFailed", { if case .moveFailed = e { return true }; return false }())
        } catch { check("unexpected error", false) }
        check("the disk is where it was", read(dir.appendingPathComponent("disk.img")) == "KEEP-ME")
        check("the firmware is back", read(dir.appendingPathComponent("u-boot.bin")) == "firmware")
        check("the picture and markers were not touched", fm.fileExists(atPath: dir.appendingPathComponent("preview.jpg").path) && fm.fileExists(atPath: dir.appendingPathComponent("installed").path))
        check("no half folder is left", !fm.fileExists(atPath: f.removed.appendingPathComponent("Fails").path))

        // the firmware move fails first
        f = try fixture()
        (m, dir) = try machineFolder(f, name: "FailsEarly", disk: "KEEP-ME-TOO")
        do {
            _ = try MachineRemoval.keepFiles(machine: m, from: dir, removedRoot: f.removed) { _, _ in throw Boom() }
            check("a failed firmware move throws", false)
        } catch {}
        check("nothing moved, nothing deleted", read(dir.appendingPathComponent("disk.img")) == "KEEP-ME-TOO" && read(dir.appendingPathComponent("u-boot.bin")) == "firmware"
              && fm.fileExists(atPath: dir.appendingPathComponent("preview.jpg").path))
        check("and no folder in Removed Machines", !fm.fileExists(atPath: f.removed.appendingPathComponent("FailsEarly").path))

        // the move says yes and the disk is not there
        f = try fixture()
        (m, dir) = try machineFolder(f, name: "Liar", disk: "STILL-HERE")
        do {
            _ = try MachineRemoval.keepFiles(machine: m, from: dir, removedRoot: f.removed) { from, to in
                if from.lastPathComponent != "disk.img" { try realMove(from, to) } // the disk "moves" and does not
            }
            check("a move that did nothing throws", false)
        } catch let e as MachineRemoval.Failure { check("noDisk", e == .noDisk) } catch {}
        check("the disk is still in the machine folder", read(dir.appendingPathComponent("disk.img")) == "STILL-HERE" && read(dir.appendingPathComponent("u-boot.bin")) == "firmware")

        // no disk: nothing to keep, nothing changed
        f = try fixture()
        (m, dir) = try machineFolder(f, name: "Empty", disk: "x")
        try fm.removeItem(at: dir.appendingPathComponent("disk.img"))
        do {
            _ = try MachineRemoval.keepFiles(machine: m, from: dir, removedRoot: f.removed)
            check("no disk throws", false)
        } catch let e as MachineRemoval.Failure { check("no disk: noDisk", e == .noDisk) } catch {}
        check("no disk: the folder is as it was", fm.fileExists(atPath: dir.appendingPathComponent("u-boot.bin").path) && fm.fileExists(atPath: dir.appendingPathComponent("preview.jpg").path))
        check("no disk: no folder made", !fm.fileExists(atPath: f.removed.appendingPathComponent("Empty").path))

        // a file Tuxedo does not know keeps its folder
        f = try fixture()
        (m, dir) = try machineFolder(f, name: "Odd", disk: "ODD-DISK", extra: ["mystery.bin": "who knows", "scratch.tmp": "t", "x.partial": "p"])
        let kept = try MachineRemoval.keepFiles(machine: m, from: dir, removedRoot: f.removed)
        check("the disk is kept", read(kept.appendingPathComponent("disk.img")) == "ODD-DISK")
        check("an unknown file stays, and so does its folder", read(dir.appendingPathComponent("mystery.bin")) == "who knows")
        check("temporary files go", !fm.fileExists(atPath: dir.appendingPathComponent("scratch.tmp").path) && !fm.fileExists(atPath: dir.appendingPathComponent("x.partial").path)
              && !fm.fileExists(atPath: dir.appendingPathComponent("preview.jpg").path) && !fm.fileExists(atPath: dir.appendingPathComponent("installed").path))
    }

    static func deletes() throws {
        let f = try fixture()
        defer { try? fm.removeItem(at: f.base) }
        let (_, dirA) = try machineFolder(f, name: "Gone", disk: "DELETE-ME")
        let (_, dirB) = try machineFolder(f, name: "Stays", disk: "NOT-THIS-ONE")
        try MachineRemoval.deleteFiles(directory: dirA, inside: f.machines)
        check("Delete Files erases the folder and its disk", !fm.fileExists(atPath: dirA.path))
        check("another machine is not touched", read(dirB.appendingPathComponent("disk.img")) == "NOT-THIS-ONE")
        try MachineRemoval.deleteFiles(directory: dirA, inside: f.machines) // twice is harmless
        do { try MachineRemoval.deleteFiles(directory: f.base, inside: f.machines); check("a delete of the parent throws", false) } catch {}
        do { try MachineRemoval.deleteFiles(directory: f.machines, inside: f.machines); check("a delete of the root throws", false) } catch {}
        do { try MachineRemoval.deleteFiles(directory: f.machines.appendingPathComponent(".."), inside: f.machines); check("a delete of .. throws", false) } catch {}
        check("the machines are still there", read(dirB.appendingPathComponent("disk.img")) == "NOT-THIS-ONE")
        // a machine named ".." keeps its files inside Removed Machines
        for hostile in ["..", ".", "../..", "/"] {
            let (h, dirH) = try machineFolder(f, name: hostile, disk: "HOSTILE-\(hostile.count)")
            let kept = try MachineRemoval.keepFiles(machine: h, from: dirH, removedRoot: f.removed)
            check("name \(hostile.debugDescription) is kept inside Removed Machines", PathGuard.isStrictlyInside(kept, root: f.removed) && read(kept.appendingPathComponent("disk.img")) == "HOSTILE-\(hostile.count)")
        }
        check("the base folder is intact", fm.fileExists(atPath: f.machines.path) && fm.fileExists(atPath: f.removed.path))
        // Keep Files never erases a disk: the bytes survive any order of success
        let (m, dirC) = try machineFolder(f, name: "Kept", disk: "SURVIVES")
        let dest = try MachineRemoval.keepFiles(machine: m, from: dirC, removedRoot: f.removed)
        check("Keep Files keeps the disk", read(dest.appendingPathComponent("disk.img")) == "SURVIVES")
    }

    static func names() {
        check("a plain name", MachineRemoval.folderName(for: "Work Debian") == "Work Debian")
        check("slashes and colons", MachineRemoval.folderName(for: "a/b:c") == "a-b-c")
        check("an empty name", MachineRemoval.folderName(for: "  ") == "Machine" && MachineRemoval.folderName(for: "") == "Machine")
        check("a leading dot would hide it", MachineRemoval.folderName(for: "..secret") == "secret" && MachineRemoval.folderName(for: "...") == "Machine")
        check("a long name is cut", MachineRemoval.folderName(for: String(repeating: "x", count: 300)).count == 100)
        let root = URL(fileURLWithPath: "/r")
        let taken: Set<String> = ["/r/A", "/r/A 2"]
        check("the next free number", MachineRemoval.uniqueFolder(named: "A", in: root, exists: { taken.contains($0.path) }).path == "/r/A 3")
        check("a free name stays", MachineRemoval.uniqueFolder(named: "B", in: root, exists: { taken.contains($0.path) }).path == "/r/B")
        check("the folder's name", MachineRemoval.removedFolder == "Removed Machines")
    }
}
