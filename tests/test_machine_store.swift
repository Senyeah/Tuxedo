// SPDX-License-Identifier: GPL-2.0-or-later
import Foundation

// The machine list on disk (MachineListStore): one bad record keeps the others and is kept itself, a missing disk keeps
// its record, machines.json.bak is the previous good file, a list that cannot be read is never overwritten (locked or
// damaged), a save that drops a record is refused, and unknown keys survive. Also rescan and the notice list.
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

    static func opened(_ root: URL) -> MachineListStore {
        let store = MachineListStore(root: root)
        _ = store.load()
        return store
    }

    static func main() throws {
        try saveAndLoad()
        try badRecord()
        try missingDisk()
        try backup()
        try neverOverwritten()
        try locked()
        try lossRefused()
        try review2()
        try unknownKeys()
        try rescan()
        try realList()
        notices()
        if failures > 0 { exit(1) }
        print("machine store: ok")
    }

    static func saveAndLoad() throws {
        let root = try temp()
        defer { try? fm.removeItem(at: root) }
        let store = MachineListStore(root: root)
        check("a save before any read is refused", store.save([machine("X")]) == .refusedUnread)
        check("a first launch: nothing", store.load() == MachineListStore.Loaded(read: ListRead(machines: [], unreadable: []), source: .none))
        let list = [machine("A"), machine("B", ram: 4096)]
        check("save writes", store.save(list).ok)
        check("a first save has no backup (no earlier good file)", !fm.fileExists(atPath: store.backupURL.path))
        let loaded = MachineListStore(root: root).load()
        check("it reads back", loaded.source == .list && loaded.read.machines == list && loaded.read.unreadable.isEmpty)
        var edited = list
        edited[0].name = "Edited"
        let first = try Data(contentsOf: store.listURL)
        check("the second save", store.save(edited).ok)
        check("the backup is the previous good file, not the new one", (try? Data(contentsOf: store.backupURL)) == first && (try? Data(contentsOf: store.listURL)) != first)
        check("a Remove empties the list", { store.willRemove(list.map(\.id)); return store.save([]).ok && MachineListStore(root: root).load().source == .list }())
    }

    static func badRecord() throws {
        let root = try temp()
        defer { try? fm.removeItem(at: root) }
        let good1 = machine("One"), good2 = machine("Three")
        let badID = UUID()
        let good1Text = String(decoding: try JSONEncoder().encode(good1), as: UTF8.self)
        let good2Text = String(decoding: try JSONEncoder().encode(good2), as: UTF8.self)
        let bad = #"{"id":"\#(badID.uuidString)","ramMB":"many","future":{"a":[1,2,3]}}"#
        try Data("[\(good1Text),\(bad),\(good2Text)]".utf8).write(to: root.appendingPathComponent("machines.json"))
        let store = MachineListStore(root: root)
        let loaded = store.load()
        check("a bad record keeps the others", loaded.source == .list && loaded.read.machines == [good1, good2])
        check("the bad record is kept raw, with its id", loaded.read.unreadable.count == 1 && loaded.read.unreadable[0].id == badID
              && String(decoding: loaded.read.unreadable[0].data, as: UTF8.self).contains("future"))
        var changed = loaded.read.machines
        changed[0].name = "Renamed"
        check("save with the bad record", store.save(changed, keeping: loaded.read.unreadable).ok)
        let again = MachineListStore(root: root).load()
        check("after a save the good records are the new ones", again.read.machines.map(\.name) == ["Renamed", "Three"])
        check("after a save the bad record is still there", again.read.unreadable.count == 1 && again.read.unreadable[0].id == badID
              && String(decoding: again.read.unreadable[0].data, as: UTF8.self).contains("[1,2,3]"))
        check("a record is not repeated", again.read.machines.count + again.read.unreadable.count == 3)
        check("a save that forgets the bad record is refused", store.save(changed) == .refusedLoss([badID]))
        try Data("[\(bad)]".utf8).write(to: root.appendingPathComponent("machines.json"))
        let s2 = MachineListStore(root: root)
        let onlyBad = s2.load()
        check("only a bad record: no machine, one kept", onlyBad.source == .list && onlyBad.read.machines.isEmpty && onlyBad.read.unreadable.count == 1)
        check("saving an empty list keeps it", s2.save([], keeping: onlyBad.read.unreadable).ok && MachineListStore(root: root).load().read.unreadable.count == 1)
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
        let root = try temp()
        defer { try? fm.removeItem(at: root) }
        opened(root).save(parts.whole + parts.installing + parts.missingDisk)
        let loaded = MachineListStore(root: root).load()
        check("the record of a machine with no disk is saved", loaded.read.machines.map(\.name) == ["Has disk", "Installing", "No disk"])
        check("the disk comes back: the machine is whole again", MachineList.partition(loaded.read.machines, diskExists: { _ in true }).missingDisk.isEmpty)
    }

    static func backup() throws {
        let root = try temp()
        defer { try? fm.removeItem(at: root) }
        let store = opened(root)
        let list = [machine("A"), machine("B")]
        store.save(list)
        store.save(list) // the second save makes the first the backup
        let garbage = Data("{{ not json \u{0}".utf8)
        try garbage.write(to: store.listURL)
        let next = MachineListStore(root: root)
        let loaded = next.load()
        check("a damaged list: the backup stands in", loaded.source == .backup && loaded.read.machines == list)
        check("nothing is lost yet: the damaged file is still there", (try? Data(contentsOf: next.listURL)) == garbage)
        var edited = list
        edited[0].name = "Edited"
        check("the first save works", next.save(edited).ok)
        let damaged = (try? fm.contentsOfDirectory(atPath: root.path).filter { $0.hasPrefix("machines.json.damaged") }) ?? []
        check("the damaged file was copied aside before it was replaced", damaged.count == 1 && (try? Data(contentsOf: root.appendingPathComponent(damaged[0]))) == garbage)
        check("the next launch reads the new list", { let f = MachineListStore(root: root).load(); return f.source == .list && f.read.machines.map(\.name) == ["Edited", "B"] }())
        try garbage.write(to: store.listURL)
        let third = MachineListStore(root: root)
        _ = third.load()
        third.save(edited)
        let damaged2 = (try? fm.contentsOfDirectory(atPath: root.path).filter { $0.hasPrefix("machines.json.damaged") }) ?? []
        check("a second damaged copy does not replace the first", damaged2.count == 2)
        try fm.removeItem(at: store.listURL)
        let gone = MachineListStore(root: root).load()
        check("a missing list: the backup stands in", gone.source == .backup && !gone.read.machines.isEmpty)
        try garbage.write(to: store.listURL)
        try garbage.write(to: store.backupURL)
        check("both damaged: unreadable", MachineListStore(root: root).load().source == .unreadable)
    }

    static func neverOverwritten() throws {
        let root = try temp()
        defer { try? fm.removeItem(at: root) }
        let url = root.appendingPathComponent("machines.json")
        let precious = Data(#"[{"id":"not a uuid","name":"Precious"} "#.utf8)
        try precious.write(to: url)
        let store = MachineListStore(root: root)
        check("unreadable and no backup", store.load().source == .unreadable)
        check("an empty save is refused", store.save([]) == .refusedUnread)
        check("a save with a new machine is refused too", store.save([machine("New")]) == .refusedUnread)
        check("the file is as it was", (try? Data(contentsOf: url)) == precious)
        check("no backup of an unreadable list", !fm.fileExists(atPath: store.backupURL.path))
        // a rescan that found machines in their folders allows the save, after a copy
        store.acceptRescan()
        let m = machine("Found")
        check("after a rescan a save works", store.save([m]).ok)
        let copies = (try? fm.contentsOfDirectory(atPath: root.path).filter { $0.hasPrefix("machines.json.damaged") }) ?? []
        check("the unreadable file was copied first", copies.count == 1 && (try? Data(contentsOf: root.appendingPathComponent(copies[0]))) == precious)
        check("the list is good now", MachineListStore(root: root).load().read.machines == [m])
    }

    /// The phone is locked: the file is there and cannot be read. After unlock the old machine must survive a save.
    static func locked() throws {
        let root = try temp()
        defer { try? fm.removeItem(at: root) }
        let old = machine("Real")
        let seed = opened(root)
        seed.save([old])
        seed.save([old]) // a backup exists too
        var isLocked = true
        let store = MachineListStore(root: root, reader: { url in
            if isLocked { throw NSError(domain: NSCocoaErrorDomain, code: NSFileReadNoPermissionError) }
            return try Data(contentsOf: url)
        })
        let first = store.load()
        check("a read that is blocked is locked, not damaged", first.source == .locked && first.read.machines.isEmpty)
        check("it needs a reload", store.needsReload)
        check("locked: every save is refused", store.save([machine("New install")]) == .refusedUnread && store.save([]) == .refusedUnread)
        isLocked = false
        let second = store.load()
        check("after unlock the list reads", second.source == .list && second.read.machines == [old] && !store.needsReload)
        var merged = second.read.machines
        merged.append(machine("New install"))
        check("then a save keeps the old machine", store.save(merged).ok)
        check("both are on disk", MachineListStore(root: root).load().read.machines.map(\.name) == ["Real", "New install"])
        // the list reads and the backup is blocked: still no save from nothing
        isLocked = true
        _ = try? fm.removeItem(at: store.listURL)
        check("a missing list with a blocked backup is locked", store.load().source == .locked)
        // a failing disk read is also blocked, never "damaged"
        let io = MachineListStore(root: root, reader: { _ in throw NSError(domain: NSPOSIXErrorDomain, code: Int(EIO)) })
        check("an I/O error is blocked", io.load().source == .locked)
        let missing = MachineListStore(root: try temp(), reader: { _ in throw NSError(domain: NSCocoaErrorDomain, code: NSFileReadNoSuchFileError) })
        check("a missing file is a first launch", missing.load().source == .none)
    }

    static func lossRefused() throws {
        let root = try temp()
        defer { try? fm.removeItem(at: root) }
        let a = machine("A"), b = machine("B"), c = machine("C")
        let store = opened(root)
        store.save([a, b, c])
        check("a save that drops a listed machine is refused", store.save([a, c]) == .refusedLoss([b.id]))
        check("the file is unchanged", MachineListStore(root: root).load().read.machines == [a, b, c])
        store.willRemove([b.id])
        check("a Remove allows it", store.save([a, c]).ok)
        check("the Remove is spent: the next loss is refused again", store.save([a]) == .refusedLoss([c.id]))
        // a failed Remove save stays pending until a save works
        let s2 = opened(root)
        s2.willRemove([c.id])
        check("a pending removal waits for a successful save", s2.save([a]).ok)
        check("added machines never count as a loss", s2.save([a, machine("D")]).ok)
    }

    static func review2() throws {
        let garbage = Data("{{ damaged".utf8)
        // 1 the file is damaged after a good load: it is copied aside, then the list is saved from memory
        var root = try temp()
        defer { try? fm.removeItem(at: root) }
        var store = opened(root)
        let a = machine("A"), b = machine("B")
        store.save([a, b])
        store = MachineListStore(root: root)
        let loaded = store.load().read.machines
        try garbage.write(to: store.listURL)
        check("damaged after a good load: the save works", store.save(loaded).ok)
        var copies = (try? fm.contentsOfDirectory(atPath: root.path).filter { $0.hasPrefix("machines.json.damaged") }) ?? []
        check("the damaged file was copied aside first", copies.count == 1 && (try? Data(contentsOf: root.appendingPathComponent(copies[0]))) == garbage)
        check("the list is good again", MachineListStore(root: root).load().read.machines == [a, b])
        try garbage.write(to: store.listURL)
        check("damaged after a good load and nothing in memory: refused", store.save([]) == .refusedUnread && (try? Data(contentsOf: store.listURL)) == garbage)
        copies = (try? fm.contentsOfDirectory(atPath: root.path).filter { $0.hasPrefix("machines.json.damaged") }) ?? []
        check("and no extra copy for a refused save", copies.count == 1)

        // 2 a copy of the list as the earlier build left it, written once
        root = try temp()
        let old = Data(#"[{"id":"\#(UUID().uuidString)","name":"Old build","ramMB":1024,"diskBytes":1,"added":1}]"#.utf8)
        try old.write(to: root.appendingPathComponent("machines.json"))
        store = MachineListStore(root: root)
        let read = store.load().read.machines
        check("an old list loads", read.count == 1)
        check("the first save", store.save(read + [machine("New")]).ok)
        check("the old file is kept once", (try? Data(contentsOf: store.beforeFormat2URL)) == old)
        store.save(read + [machine("New"), machine("Newer")])
        store.save(read)
        check("later saves do not touch it", (try? Data(contentsOf: store.beforeFormat2URL)) == old)
        let none = try temp()
        let fresh = opened(none)
        fresh.save([machine("X")])
        fresh.save([machine("X")])
        check("no old file, no copy", !fm.fileExists(atPath: fresh.beforeFormat2URL.path))

        // 3 a backup that cannot be written does not stop the save
        root = try temp()
        store = opened(root)
        store.save([a])
        try fm.createDirectory(at: store.backupURL, withIntermediateDirectories: true) // a directory is in the way
        check("the main save goes through", store.save([a, b]).ok)
        check("the failure is reported", store.backupFailed)
        check("the list is written", MachineListStore(root: root).load().read.machines == [a, b])
        try fm.removeItem(at: store.backupURL)
        store.save([a, b])
        check("a later good write clears it", !store.backupFailed)

        // 4 a removal that failed is not pending any more
        root = try temp()
        store = opened(root)
        store.save([a, b])
        store.willRemove([b.id])
        store.cancelRemoval([b.id])
        check("after a cancelled removal the loss rule holds again", store.save([a]) == .refusedLoss([b.id]))
        store.willRemove([b.id])
        check("and a real removal still works", store.save([a]).ok)

        // 6 the problem a screen may show
        check("problems", MachineListStore.Saved.saved.problem == nil && MachineListStore.Saved.refusedUnread.problem == .listNotRead
              && MachineListStore.Saved.refusedLoss([a.id, b.id]).problem == .wouldLoseRecords(2) && MachineListStore.Saved.failed.problem == .writeFailed)

        // 8 an empty save on a list that came from the backup is refused
        root = try temp()
        store = opened(root)
        store.save([a, b])
        store.save([a, b])
        try garbage.write(to: store.listURL)
        store = MachineListStore(root: root)
        check("the backup stands in", store.load().source == .backup)
        check("an empty save is refused", store.save([]) == .refusedUnread)
        check("the damaged file is untouched", (try? Data(contentsOf: store.listURL)) == garbage)
        check("with a record it works", store.save([a]).ok)

        // 9 the file was replaced from outside: its other records join memory
        root = try temp()
        store = opened(root)
        let c = machine("C")
        store.save([a])
        let outside = MachineListStore(root: root)
        _ = outside.load()
        outside.save([a, b, c])
        check("memory has only A: the save is refused", store.save([a]) == .refusedLoss([b.id, c.id].sorted { $0.uuidString < $1.uuidString }))
        guard let merged = store.reconcile([a], keeping: []) else { return check("reconcile reads", false) }
        check("A stays, B and C come from disk", Set(merged.machines.map(\.name)) == ["A", "B", "C"] && merged.machines.first?.name == "A")
        check("the merged list saves", store.save(merged.machines, keeping: merged.unreadable).ok)
        check("all three are on disk", MachineListStore(root: root).load().read.machines.count == 3)
        // memory wins for a record in both
        var edited = a
        edited.name = "A edited"
        let m2 = store.reconcile([edited], keeping: [])!
        check("memory wins for a record in both", m2.machines.first { $0.id == a.id }?.name == "A edited" && m2.machines.count == 3)
        // a removed record does not come back
        store.willRemove([c.id])
        check("a removal on purpose is not merged back", store.reconcile([a], keeping: [])!.machines.contains { $0.id == c.id } == false)
        // an unparsable file is not merged
        try garbage.write(to: store.listURL)
        check("an unreadable file gives nothing to merge", store.reconcile([a], keeping: []) == nil)
        // a disk-only bad record is kept
        let badID = UUID()
        try Data(#"[{"id":"\#(badID.uuidString)","ramMB":"x"}]"#.utf8).write(to: store.listURL)
        check("a bad record only on disk is kept", store.reconcile([a], keeping: [])!.unreadable.first?.id == badID)
    }

    static func unknownKeys() throws {
        let root = try temp()
        defer { try? fm.removeItem(at: root) }
        let id = UUID()
        let json = """
        [{"id":"\(id.uuidString)","name":"M","ramMB":2048,"diskBytes":1,"added":785000000.25,"folders":[{"id":"\(UUID().uuidString)","name":"P","bookmark":"AQID","mode":"readWrite"}],
          "futureKey":{"a":[1,2,{"b":true}]},"anotherFuture":"x"}]
        """
        try Data(json.utf8).write(to: root.appendingPathComponent("machines.json"))
        let store = MachineListStore(root: root)
        var machines = store.load().read.machines
        check("a record with unknown keys loads", machines.count == 1 && machines[0].id == id)
        machines[0].name = "Renamed"
        machines[0].folders = nil // a known key that is removed must stay removed
        check("save", store.save(machines).ok)
        let after = (try? JSONSerialization.jsonObject(with: Data(contentsOf: store.listURL))) as? [[String: Any]]
        check("the unknown keys are still there", after?.first?["futureKey"] != nil && after?.first?["anotherFuture"] as? String == "x")
        check("the nested value is intact", ((after?.first?["futureKey"] as? [String: Any])?["a"] as? [Any])?.count == 3)
        check("a known key that was removed does not come back", after?.first?["folders"] == nil && after?.first?["name"] as? String == "Renamed")
        check("the machine still reads the same", MachineListStore(root: root).load().read.machines == machines)
        check("known keys are the record's own", MachineListStore.knownKeys.isSuperset(of: ["id", "name", "ramMB", "diskBytes", "folders", "issue", "onClose", "requireFaceID", "additionsReport"]) && !MachineListStore.knownKeys.contains("futureKey"))
        // every key a full record writes is known
        var full = machine("Full")
        full.onClose = .keepRunning; full.requireFaceID = .everyReturn; full.issue = MachineIssue(.lowStorage); full.osName = "x"; full.screenWidth = 1; full.screenHeight = 1
        full.screenFollowsExternal = true; full.lastExternalScreen = PixelSize(width: 1, height: 1); full.accel = true; full.video = true; full.encode = true; full.wholeScreen = true
        full.sharesVault = false; full.showsConsole = true; full.additionsReport = AdditionsReport(n: 1); full.additionsPromptDismissed = true
        full.folders = [SharedFolder(name: "F", bookmark: Data([1]))]
        let keys = Set(((try? JSONSerialization.jsonObject(with: JSONEncoder().encode(full))) as? [String: Any])?.keys.map { $0 } ?? [])
        check("every written key is known", keys.subtracting(MachineListStore.knownKeys).isEmpty)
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
        let known = UUID(), lost = UUID(), cut = UUID(), unmarked = UUID(), badID = UUID(), badCut = UUID(), flying = UUID(), duplicating = UUID()
        try folder(known, files: complete)
        try folder(lost, files: complete)
        try folder(cut, files: ["installing": "", "disk.img": "x"])
        try folder(unmarked, files: ["disk.img": "x"])
        try folder(badID, files: complete)
        try folder(badCut, files: ["installing": "", "disk.img": "x"])
        try folder(flying, files: complete) // a job in flight: a complete-looking folder
        var withInstalling = complete
        withInstalling["installing"] = ""
        try folder(duplicating, files: withInstalling) // installed written, installing not yet removed
        try fm.createDirectory(at: root.appendingPathComponent("not-a-machine"), withIntermediateDirectories: true)
        try "list".write(to: root.appendingPathComponent("machines.json"), atomically: true, encoding: .utf8)
        let result = MachineListStore.rescan(root: root, known: [known], skip: [flying], badRecordIDs: [badID, badCut], defaultRAMMB: 1024)
        check("a finished folder that nothing lists comes back, with its settings", result.recovered.contains { $0.id == lost && $0.name == "Found" && $0.ramMB == 3072 && $0.cpus == 3 })
        check("a finished folder with a bad record comes back", result.recovered.contains { $0.id == badID })
        check("a listed folder is skipped", !result.recovered.contains { $0.id == known })
        check("a job in flight is skipped", !result.recovered.contains { $0.id == flying } && !result.kept.map(\.lastPathComponent).contains(flying.uuidString))
        check("a folder with the installing marker is never recovered", !result.recovered.contains { $0.id == duplicating })
        check("it is kept (it has both markers)", result.kept.map(\.lastPathComponent).contains(duplicating.uuidString))
        check("only a cut-short folder with no record is removable", result.removable.map(\.lastPathComponent) == [cut.uuidString])
        check("a cut-short folder with a bad record is kept", result.kept.map(\.lastPathComponent).contains(badCut.uuidString))
        check("a folder with no marker is kept", result.kept.map(\.lastPathComponent).contains(unmarked.uuidString))
        check("other names are ignored", !result.kept.map(\.lastPathComponent).contains("not-a-machine"))
        // listing is by id: a second rescan with the machine known finds nothing new
        let again = MachineListStore.rescan(root: root, known: [known, lost, badID], skip: [flying], defaultRAMMB: 1024)
        check("a second rescan lists nothing twice", again.recovered.isEmpty)
    }

    /// The real list from the phone (read only; a copy): load, save, load again.
    static func realList() throws {
        let path = ProcessInfo.processInfo.environment["TUX_REAL_LIST"] ?? ""
        guard let original = fm.contents(atPath: path) else { print("skipped: no real list at \(path)"); return }
        let root = try temp()
        defer { try? fm.removeItem(at: root) }
        try original.write(to: root.appendingPathComponent("machines.json"))
        let store = MachineListStore(root: root)
        let loaded = store.load()
        check("the real list loads", loaded.source == .list && loaded.read.machines.count == 1 && loaded.read.unreadable.isEmpty)
        check("the real record has its settings", loaded.read.machines[0].name == "Debian" && loaded.read.machines[0].ramMB == 6144 && loaded.read.machines[0].folders?.count == 2)
        var m = loaded.read.machines
        m[0].lastUsed = m[0].lastUsed.map { $0.addingTimeInterval(1) }
        check("save", store.save(m).ok && store.save(m).ok)
        let objects = { (d: Data) in (try? JSONSerialization.jsonObject(with: d)) as? [[String: Any]] }
        let before = objects(original)!, after = objects(try Data(contentsOf: store.listURL))!
        check("the same keys after a save", Set(before[0].keys) == Set(after[0].keys))
        check("nested keys survive", Set((before[0]["additionsReport"] as? [String: Any])?.keys.map { $0 } ?? []) == Set((after[0]["additionsReport"] as? [String: Any])?.keys.map { $0 } ?? []))
        let reread = MachineListStore(root: root).load().read.machines
        check("it reads back the same", reread == m)
        check("the disk size and the folder bookmark are the same", reread[0].diskBytes == loaded.read.machines[0].diskBytes && reread[0].folders == loaded.read.machines[0].folders)
        check("the backup is the previous file", MachineList.read((try? Data(contentsOf: store.backupURL)) ?? Data())?.machines.count == 1)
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
              && [MachineNotice.Kind.addFailed, .exportFailed, .duplicateFailed, .exportStopped, .listUnreadable, .saveFailed, .folderKept].allSatisfy { !MachineNotice(kind: $0).running })
        let once = list.postOnce(MachineNotice(kind: .saveFailed))
        let twice = list.postOnce(MachineNotice(kind: .saveFailed))
        check("postOnce does not repeat a kind", once == twice && list.items.filter { $0.kind == .saveFailed }.count == 1)
    }
}
