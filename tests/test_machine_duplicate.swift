// SPDX-License-Identifier: GPL-2.0-or-later
import Foundation

// Duplicate (MachineDuplicate): a copy under a new id and name, no report, no wallet, settings and folders kept; a copy
// that fails or is cancelled at any step leaves nothing, and the original is never touched.
@main
struct MachineDuplicateTests {
    static var failures = 0

    static func check(_ what: String, _ ok: Bool) {
        if !ok {
            print("FAIL \(what)")
            failures += 1
        }
    }

    static let fm = FileManager.default
    struct Boom: Error {}

    static func read(_ url: URL) -> String? { try? String(contentsOf: url, encoding: .utf8) }

    static func fixture() throws -> (root: URL, source: VirtualMachine, dir: URL) {
        let root = fm.temporaryDirectory.appendingPathComponent("machine-duplicate-\(UUID().uuidString)")
        var m = VirtualMachine(name: "Work Debian", ramMB: 6144, diskBytes: 123)
        m.cpus = 4
        m.touchInput = true
        m.accel = true
        m.osName = "Debian 13"
        m.guestUser = "tux"
        m.lastUsed = Date(timeIntervalSinceReferenceDate: 785_000_000)
        m.onClose = .shutDown
        m.requireFaceID = .everyReturn
        m.sharesVault = false
        m.additionsReport = AdditionsReport(n: 3, agent: "1.11.0", protocolVersion: 1)
        m.additionsPromptDismissed = true
        m.issue = MachineIssue(.restartForAdditions)
        m.folders = [SharedFolder(name: "Projects", bookmark: Data([1, 2, 3]), mode: .copyOnWrite, displayPath: "iCloud Drive › Projects")]
        m.forwards = [PortForward(name: "SSH", phonePort: 2222, guestPort: 22)]
        let dir = root.appendingPathComponent(m.id.uuidString)
        try fm.createDirectory(at: dir, withIntermediateDirectories: true)
        for (k, v) in ["disk.img": "ORIGINAL-DISK", "u-boot.bin": "firmware", "installed": "Debian 13\n", "preview.jpg": "jpeg"] {
            try v.write(to: dir.appendingPathComponent(k), atomically: true, encoding: .utf8)
        }
        return (root, m, dir)
    }

    static func folders(_ root: URL) -> Set<String> { Set((try? fm.contentsOfDirectory(atPath: root.path)) ?? []) }

    static func main() throws {
        try success()
        try failureAtEachStep()
        try cancelAtEachStep()
        try space()
        names()
        if failures > 0 { exit(1) }
        print("machine duplicate: ok")
    }

    static func success() throws {
        let (root, source, dir) = try fixture()
        defer { try? fm.removeItem(at: root) }
        let copy = try MachineDuplicate.run(source: source, from: dir, newName: "  Work Debian Copy ", root: root, free: 50 << 30)
        check("a new id and a trimmed name", copy.id != source.id && copy.name == "Work Debian Copy")
        let newDir = root.appendingPathComponent(copy.id.uuidString)
        check("the disk is a copy", read(newDir.appendingPathComponent("disk.img")) == "ORIGINAL-DISK" && read(newDir.appendingPathComponent("u-boot.bin")) == "firmware")
        check("the copy names itself", MachineFolder.info(newDir)?.name == "Work Debian Copy" && read(newDir.appendingPathComponent("installed")) == "Debian 13")
        check("no installing marker is left", !fm.fileExists(atPath: newDir.appendingPathComponent("installing").path))
        check("the picture is not copied", !fm.fileExists(atPath: newDir.appendingPathComponent("preview.jpg").path))
        check("no last use, no report, no issue", copy.lastUsed == nil && copy.additionsReport == nil && copy.issue == nil && copy.install == nil)
        check("the settings copy", copy.ramMB == 6144 && copy.cpus == 4 && copy.touchInput == true && copy.accel == true && copy.guestUser == "tux" && copy.osName == "Debian 13"
              && copy.onClose == .shutDown && copy.requireFaceID == .everyReturn && copy.sharesVault == false && copy.diskBytes == 123)
        check("folders and forwards copy as they are", copy.folders == source.folders && copy.forwards == source.forwards)
        check("Not now on the account prompt copies (the account is set up)", copy.additionsPromptDismissed == true)
        check("the original is untouched", read(dir.appendingPathComponent("disk.img")) == "ORIGINAL-DISK" && fm.fileExists(atPath: dir.appendingPathComponent("preview.jpg").path))
        check("two folders in the root", folders(root) == [source.id.uuidString, copy.id.uuidString])
        // the copy is whole: a rescan lists it
        let rescan = MachineListStore.rescan(root: root, known: [source.id], defaultRAMMB: 1024)
        check("a rescan recovers the copy with its settings", rescan.recovered.count == 1 && rescan.recovered[0].id == copy.id && rescan.recovered[0].ramMB == 6144 && rescan.recovered[0].onClose == .shutDown)
        // a second duplicate is another machine
        let second = try MachineDuplicate.run(source: source, from: dir, newName: "Again", root: root, free: 0)
        check("a second copy is its own folder", second.id != copy.id && folders(root).count == 3)
    }

    static func failureAtEachStep() throws {
        // copy 1 is the firmware, copy 2 the disk
        for failAt in 1...2 {
            let (root, source, dir) = try fixture()
            defer { try? fm.removeItem(at: root) }
            var calls = 0
            do {
                _ = try MachineDuplicate.run(source: source, from: dir, newName: "Copy", root: root, free: 50 << 30, copy: { from, to in
                    calls += 1
                    if calls == failAt { throw Boom() }
                    try fm.copyItem(at: from, to: to)
                })
                check("a copy that fails throws (\(failAt))", false)
            } catch let e as MachineDuplicate.Failure {
                check("it throws copyFailed (\(failAt))", { if case .copyFailed = e { return true }; return false }())
            } catch { check("unexpected error", false) }
            check("a failed copy leaves nothing (\(failAt))", folders(root) == [source.id.uuidString])
            check("the original is whole (\(failAt))", read(dir.appendingPathComponent("disk.img")) == "ORIGINAL-DISK" && read(dir.appendingPathComponent("u-boot.bin")) == "firmware")
        }
        // the disk copy starts and leaves half a file
        let (root, source, dir) = try fixture()
        defer { try? fm.removeItem(at: root) }
        do {
            _ = try MachineDuplicate.run(source: source, from: dir, newName: "Copy", root: root, free: 0, copy: { from, to in
                if from.lastPathComponent == "disk.img" {
                    try "HALF".write(to: to, atomically: true, encoding: .utf8)
                    throw Boom()
                }
                try fm.copyItem(at: from, to: to)
            })
        } catch {}
        check("half a disk is removed with its folder", folders(root) == [source.id.uuidString])
    }

    static func cancelAtEachStep() throws {
        // the flag is read after the marker, after the firmware and after the disk
        for stop in 1...3 {
            let (root, source, dir) = try fixture()
            defer { try? fm.removeItem(at: root) }
            var reads = 0
            do {
                _ = try MachineDuplicate.run(source: source, from: dir, newName: "Copy", root: root, free: 0, cancelled: { reads += 1; return reads >= stop })
                check("cancel at read \(stop) throws", false)
            } catch let e as MachineDuplicate.Failure {
                check("it throws cancelled (\(stop))", e == .cancelled)
            } catch { check("unexpected error", false) }
            check("a cancelled copy leaves nothing (\(stop))", folders(root) == [source.id.uuidString])
            check("the original is whole after cancel (\(stop))", read(dir.appendingPathComponent("disk.img")) == "ORIGINAL-DISK")
        }
        let flag = JobCancel()
        check("the flag starts clear", !flag.isSet)
        flag.set()
        check("it sets", flag.isSet)
        flag.reset()
        check("it resets", !flag.isSet)
    }

    static func space() throws {
        let (root, source, dir) = try fixture()
        defer { try? fm.removeItem(at: root) }
        let least = MachineDuplicate.leastFreeBytes
        check("the least is 1 GB", least == 1 << 30)
        do {
            _ = try MachineDuplicate.run(source: source, from: dir, newName: "Copy", root: root, free: least - 1)
            check("under 1 GB free is refused", false)
        } catch let e as MachineDuplicate.Failure { check("it says how much is free", e == .lowSpace(free: least - 1)) } catch {}
        check("nothing was made", folders(root) == [source.id.uuidString])
        check("exactly 1 GB is allowed", (try? MachineDuplicate.run(source: source, from: dir, newName: "Exact", root: root, free: least)) != nil)
        check("an unknown figure is allowed", (try? MachineDuplicate.run(source: source, from: dir, newName: "Unknown", root: root, free: 0)) != nil)
        do { _ = try MachineDuplicate.run(source: source, from: dir, newName: "   ", root: root, free: 0); check("an empty name is refused", false) } catch let e as MachineDuplicate.Failure { check("invalidName", e == .invalidName) } catch {}
        for bad in [".", "..", " .. ", "a/b", "../x", "a\u{0}b"] {
            do { _ = try MachineDuplicate.run(source: source, from: dir, newName: bad, root: root, free: 0); check("name \(bad.debugDescription) is refused", false) } catch let e as MachineDuplicate.Failure { check("invalidName for \(bad.debugDescription)", e == .invalidName) } catch {}
        }
        check("no hostile name touched the root", folders(root).count == 3 && fm.fileExists(atPath: dir.path))
        // while it copies, the marker names the source (launch cleanup may remove the folder only then)
        var seen: String?
        let probe = try MachineDuplicate.run(source: source, from: dir, newName: "Probe", root: root, free: 0, newID: UUID(), copy: { from, to in
            seen = seen ?? (try? String(contentsOf: to.deletingLastPathComponent().appendingPathComponent("installing"), encoding: .utf8))
            try fm.copyItem(at: from, to: to)
        })
        check("the installing marker names the source", seen.flatMap(JobMarker.duplicateSource) == source.id && probe.id != source.id)
        let fixed = UUID()
        let withID = try MachineDuplicate.run(source: source, from: dir, newName: "Fixed id", root: root, free: 0, newID: fixed)
        check("the caller can choose the new id", withID.id == fixed && fm.fileExists(atPath: root.appendingPathComponent(fixed.uuidString).path))
        try fm.removeItem(at: dir.appendingPathComponent("disk.img"))
        do { _ = try MachineDuplicate.run(source: source, from: dir, newName: "NoDisk", root: root, free: 0); check("no disk is refused", false) } catch let e as MachineDuplicate.Failure { check("noDisk", e == .noDisk) } catch {}
        check("and nothing is left by it", folders(root).count == 5)
    }

    static func names() {
        check("a copy", MachineDuplicate.defaultName(of: "Work Debian", existing: ["Work Debian"]) == "Work Debian Copy")
        check("the next copy", MachineDuplicate.defaultName(of: "Work Debian", existing: ["Work Debian Copy"]) == "Work Debian Copy 2")
        check("and the next", MachineDuplicate.defaultName(of: "Work Debian", existing: ["Work Debian Copy", "Work Debian Copy 2"]) == "Work Debian Copy 3")
        check("a gap is filled in order", MachineDuplicate.defaultName(of: "W", existing: ["W Copy", "W Copy 3"]) == "W Copy 2")
    }
}
