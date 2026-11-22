// SPDX-License-Identifier: GPL-2.0-or-later
import Foundation

// Launch cleanup (LaunchCleanup.decide): a folder with a real disk is never removed unless a duplicate of this app that
// can be made again; every folder shape, as facts and as real folders.
@main
struct LaunchCleanupTests {
    static var failures = 0
    static func check(_ what: String, _ ok: Bool) { if !ok { print("FAIL \(what)"); failures += 1 } }
    static let fm = FileManager.default
    static let big: Int64 = 8 << 20

    static func facts(installing: Bool = false, installed: Bool = false, bytes: Int64 = 0, recoverable: Bool = false, dup: Bool = false, source: Bool = false) -> FolderFacts {
        FolderFacts(installing: installing, installed: installed, diskBytes: bytes, recoverable: recoverable, isDuplicate: dup, sourcePresent: source)
    }

    static func main() throws {
        // every shape as facts
        check("a finished folder is recovered", LaunchCleanup.decide(facts(installed: true, bytes: big, recoverable: true)) == .recover)
        check("a finished small one too", LaunchCleanup.decide(facts(installed: true, bytes: 4, recoverable: true)) == .recover)
        check("a cut install with no disk goes", LaunchCleanup.decide(facts(installing: true)) == .remove)
        check("a cut install with a tiny disk goes", LaunchCleanup.decide(facts(installing: true, bytes: 1000)) == .remove)
        check("a cut folder with a real disk stays (a moved import)", LaunchCleanup.decide(facts(installing: true, bytes: big)) == .keep)
        check("a disk of exactly the limit stays", LaunchCleanup.decide(facts(installing: true, bytes: LaunchCleanup.trivialBytes)) == .keep)
        check("one byte under the limit goes", LaunchCleanup.decide(facts(installing: true, bytes: LaunchCleanup.trivialBytes - 1)) == .remove)
        check("a duplicate with its source goes", LaunchCleanup.decide(facts(installing: true, bytes: big, dup: true, source: true)) == .remove)
        check("a duplicate with no source stays", LaunchCleanup.decide(facts(installing: true, bytes: big, dup: true, source: false)) == .keep)
        check("both markers stay", LaunchCleanup.decide(facts(installing: true, installed: true, bytes: big)) == .keep)
        check("both markers and a duplicate stay", LaunchCleanup.decide(facts(installing: true, installed: true, bytes: big, dup: true, source: true)) == .keep)
        check("no marker with a disk stays", LaunchCleanup.decide(facts(bytes: big)) == .keep)
        check("an empty folder stays", LaunchCleanup.decide(facts()) == .keep)
        check("an installed marker that does not recover stays", LaunchCleanup.decide(facts(installed: true, bytes: big)) == .keep)
        check("the duplicate marker text", JobMarker.duplicateSource(JobMarker.duplicate(of: UUID(uuidString: "6E2B1C1D-3F4A-4B5C-8D9E-0A1B2C3D4E5F")!)) == UUID(uuidString: "6E2B1C1D-3F4A-4B5C-8D9E-0A1B2C3D4E5F"))
        check("an empty or odd marker names no source", JobMarker.duplicateSource("") == nil && JobMarker.duplicateSource("duplicate:nope") == nil && JobMarker.duplicateSource("import") == nil)

        // and as real folders
        let root = fm.temporaryDirectory.appendingPathComponent("launch-cleanup-\(UUID().uuidString)")
        try fm.createDirectory(at: root, withIntermediateDirectories: true)
        defer { try? fm.removeItem(at: root) }
        func folder(_ files: [String: Data]) throws -> (UUID, URL) {
            let id = UUID()
            let dir = root.appendingPathComponent(id.uuidString)
            try fm.createDirectory(at: dir, withIntermediateDirectories: true)
            for (k, v) in files { try v.write(to: dir.appendingPathComponent(k)) }
            return (id, dir)
        }
        func fate(_ id: UUID, _ dir: URL) -> String {
            switch MachineList.leftover(id: id, folder: dir, defaultRAMMB: 1024) {
            case .recover: return "recover"
            case .remove: return "remove"
            case .keep: return "keep"
            }
        }
        let bigDisk = Data(repeating: 7, count: 4 << 20), json = Data(#"{"format":2,"name":"M","ramMB":2048}"#.utf8), fw = Data("fw".utf8)
        let complete: [String: Data] = ["installed": Data("Debian\n".utf8), "machine.json": json, "disk.img": bigDisk, "u-boot.bin": fw]
        let (a, da) = try folder(complete)
        check("real: complete", fate(a, da) == "recover")
        var both = complete; both["installing"] = Data()
        let (b, db) = try folder(both)
        check("real: both markers are kept", fate(b, db) == "keep")
        let (c, dc) = try folder(["installing": Data(), "disk.img": bigDisk])
        check("real: a moved import (installing, big disk) is kept, and its disk is still there", fate(c, dc) == "keep" && fm.fileExists(atPath: dc.appendingPathComponent("disk.img").path))
        let (d, dd) = try folder(["installing": Data(), "disk.img": Data("x".utf8)])
        check("real: installing with a tiny disk goes", fate(d, dd) == "remove")
        let (e, de) = try folder(["installing": Data()])
        check("real: installing alone goes", fate(e, de) == "remove")
        let (src, _) = try folder(complete)
        let (f, df) = try folder(["installing": Data(JobMarker.duplicate(of: src).utf8), "disk.img": bigDisk, "u-boot.bin": fw])
        check("real: a duplicate with its source goes", fate(f, df) == "remove")
        let (g, dg) = try folder(["installing": Data(JobMarker.duplicate(of: UUID()).utf8), "disk.img": bigDisk])
        check("real: a duplicate whose source is gone is kept", fate(g, dg) == "keep")
        let (h, dh) = try folder(["disk.img": bigDisk])
        check("real: no marker is kept", fate(h, dh) == "keep")
        let (i, di) = try folder([:])
        check("real: empty is kept", fate(i, di) == "keep")
        var newer = complete; newer["machine.json"] = Data(#"{"format":9,"name":"F"}"#.utf8)
        let (j, dj) = try folder(newer)
        check("real: a newer-format folder is kept", fate(j, dj) == "keep")
        if failures > 0 { exit(1) }
        print("launch cleanup: ok")
    }
}
