// SPDX-License-Identifier: GPL-2.0-or-later
import Foundation

// The machine list on disk (MachineListStore): one bad record keeps the others and is kept itself, a missing disk keeps
// its record, machines.json.bak stands in for a damaged list, and a list that cannot be read is never overwritten by an
// empty one. Also the notice list and the rescan. Pure Foundation.
@main
struct MachineStoreTests {
    static var failures = 0

    static func check(_ what: String, _ ok: Bool) {
        if !ok {
            print("FAIL \(what)")
            failures += 1
        }
    }

    static let fm = FileManager.default

    static func temp() throws -> URL {
        let dir = fm.temporaryDirectory.appendingPathComponent("machine-store-\(UUID().uuidString)")
        try fm.createDirectory(at: dir, withIntermediateDirectories: true)
        return dir
    }

    static func machine(_ name: String, ram: Int = 2048) -> VirtualMachine {
        var m = VirtualMachine(name: name, ramMB: ram, diskBytes: 16 << 30)
        m.guestUser = "tux"
        m.cpus = 4
        m.touchInput = true
        m.forwards = [PortForward(name: "SSH", phonePort: 2222, guestPort: 22)]
        m.lastUsed = Date(timeIntervalSinceReferenceDate: 785_123_456.5)
        return m
    }

    static func main() throws {
        try saveAndLoad()
        try badRecord()
        try missingDisk()
        try backup()
        try neverOverwritten()
        try rescan()
        notices()
        if failures > 0 { exit(1) }
        print("machine store: ok")
    }

    static func saveAndLoad() throws {
        let root = try temp()
        defer { try? fm.removeItem(at: root) }
        let store = MachineListStore(root: root)
        check("a first launch: nothing", store.load() == MachineListStore.Loaded(read: ListRead(machines: [], unreadable: []), source: .none))
        let list = [machine("A"), machine("B", ram: 4096)]
        check("save writes", store.save(list))
        let loaded = MachineListStore(root: root).load()
        check("it reads back", loaded.source == .list && loaded.read.machines == list && loaded.read.unreadable.isEmpty)
        check("the backup is written at each good save", (try? Data(contentsOf: store.backupURL)) == (try? Data(contentsOf: store.listURL)))
        check("an empty list is a good list when nothing was damaged", store.save([]) && MachineListStore(root: root).load().source == .list)
    }

    static func badRecord() throws {
        let root = try temp()
        defer { try? fm.removeItem(at: root) }
        let good1 = machine("One"), good2 = machine("Three")
        let badID = UUID()
        let good1Text = String(decoding: try JSONEncoder().encode(good1), as: UTF8.self)
        let good2Text = String(decoding: try JSONEncoder().encode(good2), as: UTF8.self)
        // the bad record has an id and a field a newer Tuxedo may have added, but no name
        let bad = #"{"id":"\#(badID.uuidString)","ramMB":"many","future":{"a":[1,2,3]}}"#
        try Data("[\(good1Text),\(bad),\(good2Text)]".utf8).write(to: root.appendingPathComponent("machines.json"))
        let store = MachineListStore(root: root)
        let loaded = store.load()
        check("a bad record keeps the others", loaded.source == .list && loaded.read.machines == [good1, good2])
        check("the bad record is kept raw, with its id", loaded.read.unreadable.count == 1 && loaded.read.unreadable[0].id == badID
              && String(decoding: loaded.read.unreadable[0].data, as: UTF8.self).contains("future"))
        // a save keeps it
        var changed = loaded.read.machines
        changed[0].name = "Renamed"
        check("save with the bad record", store.save(changed, keeping: loaded.read.unreadable))
        let again = MachineListStore(root: root).load()
        check("after a save the good records are the new ones", again.read.machines.map(\.name) == ["Renamed", "Three"])
        check("after a save the bad record is still there", again.read.unreadable.count == 1 && again.read.unreadable[0].id == badID
              && String(decoding: again.read.unreadable[0].data, as: UTF8.self).contains("[1,2,3]"))
        check("a record is not repeated", again.read.machines.count + again.read.unreadable.count == 3)
        // only bad records
        try Data("[\(bad)]".utf8).write(to: root.appendingPathComponent("machines.json"))
        let onlyBad = MachineListStore(root: root).load()
        check("only a bad record: no machine, one kept", onlyBad.source == .list && onlyBad.read.machines.isEmpty && onlyBad.read.unreadable.count == 1)
        check("saving an empty list keeps it", store.save([], keeping: onlyBad.read.unreadable) && MachineListStore(root: root).load().read.unreadable.count == 1)
        // not a list at all, and a list of non-objects
        check("an object is not a list", MachineList.read(Data(#"{"a":1}"#.utf8)) == nil)
        check("a list of numbers: all unreadable", MachineList.read(Data("[1,2]".utf8))?.machines.isEmpty == true && MachineList.read(Data("[1,2]".utf8))?.unreadable.count == 2)
    }

    static func missingDisk() throws {
        let a = machine("Has disk"), b = machine("No disk")
        var installing = machine("Installing")
        installing.install = InstallState(image: InstallImage(id: "d", name: "Debian", version: "1", kind: "linux", diskURL: URL(string: "https://x/d")!, diskBytes: 1,
            diskSHA256: "", unpackedBytes: 1, logicalBytes: 1, firmwareURL: URL(string: "https://x/f")!, firmwareBytes: 1, firmwareSHA256: ""))
        let parts = MachineList.partition([a, b, installing], diskExists: { $0.name == "Has disk" })
        check("a missing disk keeps its record apart", parts.whole.map(\.name) == ["Has disk"] && parts.missingDisk.map(\.name) == ["No disk"])
        check("an install has no disk yet and is not missing one", parts.installing.map(\.name) == ["Installing"])
        // it survives a save and a load
        let root = try temp()
        defer { try? fm.removeItem(at: root) }
        let store = MachineListStore(root: root)
        store.save(parts.whole + parts.installing + parts.missingDisk)
        let loaded = MachineListStore(root: root).load()
        check("the record of a machine with no disk is saved", loaded.read.machines.map(\.name) == ["Has disk", "Installing", "No disk"])
        check("the disk comes back: the machine is whole again", MachineList.partition(loaded.read.machines, diskExists: { _ in true }).missingDisk.isEmpty)
    }

    static func backup() throws {
        let root = try temp()
        defer { try? fm.removeItem(at: root) }
        let store = MachineListStore(root: root)
        let list = [machine("A"), machine("B")]
        store.save(list)
        let garbage = Data("{{ not json \u{0}".utf8)
        try garbage.write(to: store.listURL)
        let next = MachineListStore(root: root)
        let loaded = next.load()
        check("a damaged list: the backup stands in", loaded.source == .backup && loaded.read.machines == list)
        check("nothing is lost yet: the damaged file is still there", (try? Data(contentsOf: next.listURL)) == garbage)
        var edited = list
        edited[0].name = "Edited"
        check("the first save works", next.save(edited))
        let damaged = (try? fm.contentsOfDirectory(atPath: root.path).filter { $0.hasPrefix("machines.json.damaged") }) ?? []
        check("the damaged file was copied aside before it was replaced", damaged.count == 1 && (try? Data(contentsOf: root.appendingPathComponent(damaged[0]))) == garbage)
        let final = MachineListStore(root: root).load()
        check("the next launch reads the new list", final.source == .list && final.read.machines.map(\.name) == ["Edited", "B"])
        // a second damage keeps the first copy
        try garbage.write(to: store.listURL)
        let third = MachineListStore(root: root)
        _ = third.load()
        third.save(edited)
        let damaged2 = (try? fm.contentsOfDirectory(atPath: root.path).filter { $0.hasPrefix("machines.json.damaged") }) ?? []
        check("a second damaged copy does not replace the first", damaged2.count == 2)
        // the list file is gone, the backup is there
        try fm.removeItem(at: store.listURL)
        let gone = MachineListStore(root: root).load()
        check("a missing list: the backup stands in", gone.source == .backup && gone.read.machines == edited)
        // the backup is damaged too
        try garbage.write(to: store.listURL)
        try garbage.write(to: store.backupURL)
        check("both damaged: unreadable", MachineListStore(root: root).load().source == .unreadable)
    }

    static func neverOverwritten() throws {
        let root = try temp()
        defer { try? fm.removeItem(at: root) }
        let url = root.appendingPathComponent("machines.json")
        let precious = Data(#"[{"id":"not a uuid","name":"Precious"} "#.utf8) // cut off in the middle
        try precious.write(to: url)
        let store = MachineListStore(root: root)
        check("unreadable and no backup", store.load().source == .unreadable)
        check("an empty save is refused", !store.save([]))
        check("it is refused again", !store.save([], keeping: []))
        check("the file is as it was", (try? Data(contentsOf: url)) == precious)
        check("no backup of an unreadable list", !fm.fileExists(atPath: store.backupURL.path))
        // a real change writes, after a copy
        let m = machine("New")
        check("a save with a machine writes", store.save([m]))
        let copies = (try? fm.contentsOfDirectory(atPath: root.path).filter { $0.hasPrefix("machines.json.damaged") }) ?? []
        check("the unreadable file was copied first", copies.count == 1 && (try? Data(contentsOf: root.appendingPathComponent(copies[0]))) == precious)
        check("the list is good now", MachineListStore(root: root).load().read.machines == [m])
    }

    static func rescan() throws {
        let root = try temp()
        defer { try? fm.removeItem(at: root) }
        func folder(_ id: UUID, files: [String: String]) throws {
            let dir = root.appendingPathComponent(id.uuidString)
            try fm.createDirectory(at: dir, withIntermediateDirectories: true)
            for (name, text) in files { try text.write(to: dir.appendingPathComponent(name), atomically: true, encoding: .utf8) }
        }
        let complete = ["installed": "Debian 13\n", "machine.json": #"{"format":2,"name":"Found","ramMB":3072,"cpus":3}"#, "disk.img": "xxxx", "u-boot.bin": "fw"]
        let known = UUID(), lost = UUID(), cut = UUID(), unmarked = UUID(), badID = UUID(), badCut = UUID()
        try folder(known, files: complete)
        try folder(lost, files: complete)
        try folder(cut, files: ["installing": "", "disk.img": "x"])
        try folder(unmarked, files: ["disk.img": "x"])
        try folder(badID, files: complete) // a bad record names it, and the folder is whole
        try folder(badCut, files: ["installing": "", "disk.img": "x"]) // a bad record names it, and the folder is cut short
        try fm.createDirectory(at: root.appendingPathComponent("not-a-machine"), withIntermediateDirectories: true)
        try "list".write(to: root.appendingPathComponent("machines.json"), atomically: true, encoding: .utf8)
        let result = MachineListStore.rescan(root: root, known: [known], badRecordIDs: [badID, badCut], defaultRAMMB: 1024)
        check("a finished folder that nothing lists comes back, with its settings", result.recovered.contains { $0.id == lost && $0.name == "Found" && $0.ramMB == 3072 && $0.cpus == 3 })
        check("a finished folder with a bad record comes back", result.recovered.contains { $0.id == badID })
        check("a listed folder is skipped", !result.recovered.contains { $0.id == known })
        check("only a cut-short folder with no record is removable", result.removable.map(\.lastPathComponent) == [cut.uuidString])
        check("a cut-short folder with a bad record is kept", result.kept.map(\.lastPathComponent).contains(badCut.uuidString))
        check("a folder with no marker is kept", result.kept.map(\.lastPathComponent).contains(unmarked.uuidString))
        check("other names are ignored", !result.kept.map(\.lastPathComponent).contains("not-a-machine"))
    }

    static func notices() {
        var list = NoticeList()
        let job = list.post(MachineNotice(kind: .exporting, machine: "Work", progress: 0))
        list.dismiss(job)
        check("a running notice cannot be dismissed", list.items.count == 1)
        list.progress(job, 0.4)
        check("progress", list.items[0].progress == 0.4)
        list.progress(job, 7)
        check("progress is clamped", list.items[0].progress == 1)
        let result = list.post(MachineNotice(kind: .exportFinished, machine: "Work"), replacing: job)
        check("the result replaces the job and keeps its place", result == job && list.items.count == 1 && list.items[0].kind == .exportFinished)
        list.progress(job, 0.2)
        check("a finished notice takes no progress", list.items[0].progress == nil)
        list.dismiss(job)
        check("a result can be dismissed", list.items.isEmpty)
        let a = list.post(MachineNotice(kind: .recordUnreadable, count: 1))
        let b = list.post(MachineNotice(kind: .machinesFound, count: 2))
        check("two notices keep their order", list.items.map(\.id) == [a, b])
        let c = list.post(MachineNotice(kind: .adding, machine: "X"))
        list.remove(c)
        check("a job removes its own notice", list.items.count == 2 && list.first(.adding) == nil)
        check("running kinds", [MachineNotice.Kind.adding, .duplicating, .exporting].allSatisfy { MachineNotice(kind: $0).running }
              && [MachineNotice.Kind.addFailed, .exportFailed, .duplicateFailed, .exportStopped, .listUnreadable].allSatisfy { !MachineNotice(kind: $0).running })
    }
}
