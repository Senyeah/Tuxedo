// SPDX-License-Identifier: GPL-2.0-or-later
import Foundation

// Names that become paths: "." and ".." never reach the file system, deletes stay inside their root, and an export
// replaces the old one only when the new one is whole.
@main
struct PathSafetyTests {
    static var failures = 0
    static func check(_ what: String, _ ok: Bool) { if !ok { print("FAIL \(what)"); failures += 1 } }
    static let fm = FileManager.default

    static func read(_ url: URL) -> String? { try? String(contentsOf: url, encoding: .utf8) }

    static func main() throws {
        names()
        try guards()
        try exports()
        if failures > 0 { exit(1) }
        print("path safety: ok")
    }

    static func names() {
        check("empty", MachineName.problem("") == .empty && MachineName.problem("  \n") == .empty)
        check(".", MachineName.problem(".") == .dotName && MachineName.problem(" .. ") == .dotName)
        check("slash", MachineName.problem("a/b") == .slash)
        check("control", MachineName.problem("a\u{0}b") == .control && MachineName.problem("a\nb") == .control && MachineName.problem("a\tb") == .control)
        check("good names", MachineName.problem("Work Debian") == nil && MachineName.problem("...x") == nil && MachineName.problem("a.b") == nil)
        for hostile in [".", "..", "...", "../..", "/", "a/../..", "\u{0}", " . "] {
            let f = MachineName.folderName(for: hostile)
            check("folder name of \(hostile.debugDescription) is one safe name", f != "." && f != ".." && !f.contains("/") && !f.hasPrefix(".") && !f.isEmpty
                  && f.unicodeScalars.allSatisfy { !CharacterSet.controlCharacters.contains($0) })
        }
        check("plain", MachineName.folderName(for: "Work Debian") == "Work Debian")
        check("colons and backslashes", MachineName.folderName(for: "a:b\\c") == "a-b-c")
        check("long", MachineName.folderName(for: String(repeating: "x", count: 300)).count == 100)
        check("cleaned keeps a good name", MachineName.cleaned(" Good ", fallback: "F") == "Good")
        check("cleaned falls back", MachineName.cleaned("..", fallback: "My/Folder") == "My-Folder" && MachineName.cleaned(nil, fallback: "") == "Machine" && MachineName.cleaned("a/b", fallback: "F") == "a-b" && MachineName.cleaned("", fallback: "F") == "F")
    }

    static func guards() throws {
        let base = fm.temporaryDirectory.appendingPathComponent("path-safety-\(UUID().uuidString)")
        let docs = base.appendingPathComponent("Documents"), exports = docs.appendingPathComponent("Exports")
        try fm.createDirectory(at: exports, withIntermediateDirectories: true)
        defer { try? fm.removeItem(at: base) }
        try "precious".write(to: docs.appendingPathComponent("keep.txt"), atomically: true, encoding: .utf8)
        check("a child is inside", PathGuard.isStrictlyInside(exports.appendingPathComponent("A"), root: exports))
        check("the root is not inside itself", !PathGuard.isStrictlyInside(exports, root: exports))
        check("the parent is not inside", !PathGuard.isStrictlyInside(docs, root: exports))
        check("Exports/.. is not inside", !PathGuard.isStrictlyInside(exports.appendingPathComponent(".."), root: exports))
        check("Exports/../x is not inside", !PathGuard.isStrictlyInside(exports.appendingPathComponent("../x"), root: exports))
        check("a sibling with the same prefix is not inside", !PathGuard.isStrictlyInside(docs.appendingPathComponent("Exports2/A"), root: exports))
        // the reviewer's case: the old code removed Exports/.. = Documents
        do { try PathGuard.remove(exports.appendingPathComponent(".."), inside: exports); check("a .. delete throws", false) } catch {}
        check("Documents is still there", read(docs.appendingPathComponent("keep.txt")) == "precious")
        for hostile in [".", "..", "...", "/", "../.."] {
            let p = ExportFolder.paths(for: hostile, in: exports)
            check("export paths for \(hostile.debugDescription) stay inside", PathGuard.isStrictlyInside(p.final, root: exports) && PathGuard.isStrictlyInside(p.partial, root: exports))
        }
        // a link on the way
        let outside = base.appendingPathComponent("Outside")
        try fm.createDirectory(at: outside, withIntermediateDirectories: true)
        try "outside".write(to: outside.appendingPathComponent("f.txt"), atomically: true, encoding: .utf8)
        try fm.createSymbolicLink(at: exports.appendingPathComponent("link"), withDestinationURL: outside)
        check("a link is not inside", !PathGuard.isStrictlyInside(exports.appendingPathComponent("link"), root: exports))
        check("under a link is not inside", !PathGuard.isStrictlyInside(exports.appendingPathComponent("link/f.txt"), root: exports))
        do { try PathGuard.remove(exports.appendingPathComponent("link/f.txt"), inside: exports); check("delete through a link throws", false) } catch {}
        check("the file behind the link is there", read(outside.appendingPathComponent("f.txt")) == "outside")
        // a real delete and a real move
        try fm.createDirectory(at: exports.appendingPathComponent("A"), withIntermediateDirectories: true)
        try PathGuard.move(exports.appendingPathComponent("A"), to: exports.appendingPathComponent("B"), inside: exports)
        check("a move inside works", fm.fileExists(atPath: exports.appendingPathComponent("B").path))
        do { try PathGuard.move(exports.appendingPathComponent("B"), to: docs.appendingPathComponent("C"), inside: exports); check("a move out throws", false) } catch {}
        try PathGuard.remove(exports.appendingPathComponent("B"), inside: exports)
        check("a delete inside works", !fm.fileExists(atPath: exports.appendingPathComponent("B").path))
        try PathGuard.remove(exports.appendingPathComponent("B"), inside: exports) // gone already: harmless
    }

    static func exports() throws {
        let base = fm.temporaryDirectory.appendingPathComponent("export-folder-\(UUID().uuidString)")
        let root = base.appendingPathComponent("Exports")
        try fm.createDirectory(at: root, withIntermediateDirectories: true)
        defer { try? fm.removeItem(at: base) }
        let p = ExportFolder.paths(for: "Work", in: root)
        check("final and partial", p.final.lastPathComponent == "Work" && p.partial.lastPathComponent == "Work.partial")
        // no earlier export: a plain move
        try fm.createDirectory(at: p.partial, withIntermediateDirectories: true)
        try "v1".write(to: p.partial.appendingPathComponent("disk"), atomically: true, encoding: .utf8)
        try ExportFolder.publish(partial: p.partial, final: p.final, inside: root)
        check("the first export is published", read(p.final.appendingPathComponent("disk")) == "v1" && !fm.fileExists(atPath: p.partial.path))
        // a second export replaces it when whole
        try fm.createDirectory(at: p.partial, withIntermediateDirectories: true)
        try "v2".write(to: p.partial.appendingPathComponent("disk"), atomically: true, encoding: .utf8)
        try ExportFolder.publish(partial: p.partial, final: p.final, inside: root)
        check("the new one replaces the old", read(p.final.appendingPathComponent("disk")) == "v2")
        check("nothing else is left in Exports", Set((try? fm.contentsOfDirectory(atPath: root.path)) ?? []) == ["Work"])
        // a swap that fails keeps the old export (the partial is missing)
        do { try ExportFolder.publish(partial: p.partial, final: p.final, inside: root); check("a missing partial throws", false) } catch {}
        check("the old export survives a failed swap", read(p.final.appendingPathComponent("disk")) == "v2")
        check("and nothing is left aside", Set((try? fm.contentsOfDirectory(atPath: root.path)) ?? []) == ["Work"])
        // a partial outside the root is refused
        do { try ExportFolder.publish(partial: base.appendingPathComponent("elsewhere"), final: p.final, inside: root); check("outside throws", false) } catch {}
        check("the export is intact", read(p.final.appendingPathComponent("disk")) == "v2")
    }
}
