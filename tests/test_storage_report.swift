// SPDX-License-Identifier: GPL-2.0-or-later
import Foundation

/// The storage report and the free-up plan over a fake file tree, and the disk walk over a real temporary folder.
@main
struct StorageReportTests {
    nonisolated(unsafe) static var failures = 0
    nonisolated(unsafe) static var checks = 0

    static func check(_ ok: @autoclosure () -> Bool, _ what: String, line: Int = #line) {
        checks += 1
        if !ok() { failures += 1; fputs("FAIL line \(line): \(what)\n", stderr) }
    }

    static let mb: Int64 = 1 << 20, gb: Int64 = 1 << 30
    static let machinesURL = URL(fileURLWithPath: "/fake/Application Support/Machines")
    static let docsURL = URL(fileURLWithPath: "/fake/Documents")
    static let d1 = Date(timeIntervalSince1970: 1_700_000_000), d2 = Date(timeIntervalSince1970: 1_700_100_000), d3 = Date(timeIntervalSince1970: 1_700_200_000)

    static func image(_ id: String, version: String = "20261115", firmware: String = "aaaaaaaaaaaa") -> LinuxImage {
        LinuxImage(id: id, name: "Debian \(id)", version: version, kind: "console", diskURL: URL(string: "https://x/\(id)")!, diskBytes: 240 * mb,
                   diskSHA256: "00", unpackedBytes: 560 * mb, logicalBytes: 3 * gb, firmwareURL: URL(string: "https://x/fw")!, firmwareBytes: 2 * mb,
                   firmwareSHA256: firmware + "bbbb", guestUser: "tux")
    }

    static func diskName(_ i: LinuxImage) -> String { "\(i.id)-\(i.version).hvsparse.lzfse" }
    static func fwName(_ i: LinuxImage) -> String { "u-boot-\(i.firmwareSHA256.prefix(12)).bin" }

    static let desktop = image("desktop"), console = image("console", firmware: "cccccccccccc")
    static let idA = UUID(), idB = UUID(), idC = UUID()

    static func base() -> StorageInput {
        var input = StorageInput(machinesURL: machinesURL, machines: nil, documentsURL: docsURL, documents: nil)
        input.records = [.init(id: idA, name: "Work", installing: false), .init(id: idB, name: "Lab", installing: true)]
        return input
    }

    static func main() {
        // An empty phone: no trees at all.
        var empty = StorageReports.make(base())
        check(empty.total == 0 && empty.segments.isEmpty && !empty.hasFreeable, "empty phone has nothing")
        check(empty.machines.map(\.name) == ["Lab", "Work"] && empty.machines.allSatisfy { $0.bytes == 0 }, "records still get rows")
        check(FreeUpPlan.make(empty).isEmpty && FreeUpPlan.make(empty).groups.isEmpty, "nothing to free on an empty phone")
        var truly = base()
        truly.records = []
        empty = StorageReports.make(truly)
        check(empty.isEmpty, "no records, no files: empty")
        check(!StorageReport(freeBytes: 0).isLow, "no free figure is not low")

        // A phone with everything. Sizes are allocated bytes, so a sparse 3 GB disk counts 700 MB.
        var input = base()
        input.known = [desktop, console]
        input.held = [console]
        input.exporting = ["Live"]
        input.freeBytes = 10 * gb
        let linuxImages = StorageNode.dir("Linux images", [
            .file(diskName(desktop), 352 * mb, modified: d1),
            .file(fwName(desktop), 2 * mb, modified: d1),
            .file(diskName(console), 240 * mb, modified: d2), // a queued install needs it
            .file("junk-1-1.hvsparse.lzfse.part", 90 * mb, modified: d1), // no row, no catalogue entry
            .file("junk-1-1.hvsparse.lzfse.part.validator", 1, modified: d2),
            .file("junk-1-1.hvsparse.lzfse.part.next.4096", 4 * mb, modified: d2),
            .file(diskName(image("beta")) + ".part", 30 * mb, modified: d3), // a known entry: Resume can start it
            .file(diskName(image("held", version: "9", firmware: "dddddddddddd")) + ".part", 50 * mb, modified: d3), // owned by a queued install
            .file("downloads.json", 3 * 1024)])
        input.held.append(image("held", version: "9", firmware: "dddddddddddd"))
        input.known.append(image("beta", firmware: "eeeeeeeeeeee"))
        input.known.append(image("junk", version: "1-1", firmware: "ffffffffffff"))
        input.machines = .dir("Machines", [
            .dir(idA.uuidString, [.file("disk.img", 700 * mb), .file("u-boot.bin", 2 * mb), .file("machine.json", 100)]),
            .dir(idB.uuidString, [.file("disk.img", 120 * mb)]),
            .dir(idC.uuidString, [.file("disk.img", 50 * mb)]), // no record: not offered, still counted
            linuxImages,
            .file("machines.json", 2048)])
        input.documents = .dir("Documents", [
            .dir("Removed Machines", [.dir("Work Debian", modified: d1, [.file("disk.img", 900 * mb, modified: d2), .file("machine.json", 90, modified: d3)])]),
            .dir("Exports", [
                .dir("Old", [.file("disk.img.hvsparse", 300 * mb, modified: d1)]),
                .dir("Cut.partial", [.file("disk.img.hvsparse", 80 * mb, modified: d2)]), // stale
                .dir("Live.partial", [.file("disk.img.hvsparse", 60 * mb)]), // being written now
                .file("stray.txt", 10)]),
            .dir("Shared", [.file("notes.txt", 4096)]),
            .file("tux.log", 8192)])
        let r = StorageReports.make(input)

        check(r.machines.map(\.name) == ["Lab", "Work"], "machine rows")
        check(r.machines.first { $0.name == "Work" }?.bytes == 702 * mb + 100, "a machine counts its whole folder")
        check(r.machines.first { $0.name == "Lab" }?.installing == true, "an installing machine is flagged")
        check(r.saved.count == 2, "two finished downloads")
        let sd = r.saved.first { $0.id == diskName(desktop) }, sc = r.saved.first { $0.id == diskName(console) }
        check(sd?.bytes == 352 * mb && sd?.inUse == false && sd?.name == "Debian desktop", "other disk files are around: the row has no firmware")
        check(sd?.urls.map(\.lastPathComponent) == [diskName(desktop)], "its urls: the disk only")
        check(sd?.urls.first?.deletingLastPathComponent() == machinesURL.appendingPathComponent("Linux images", isDirectory: true), "urls sit in the folder")
        check(sc?.inUse == true, "a download shared with a queued install is in use")
        check(r.unfinished.map(\.id) == ["beta-20261115.hvsparse.lzfse", "junk-1-1.hvsparse.lzfse"], "unfinished: no row owns them")
        let junk = r.unfinished.first { $0.id.hasPrefix("junk") }!
        check(junk.bytes == 94 * mb + 1 && junk.date == d2 && junk.urls.count == 3 && junk.image?.id == "junk" && junk.name == "Debian junk", "part, validator and parked part count together")
        check(r.unfinished.first { $0.id.hasPrefix("beta") }?.image?.id == "beta", "a known unfinished download can resume")
        check(r.unfinished.allSatisfy { !$0.id.hasPrefix("held") }, "a queued install's part is never listed")
        check(r.kept.map(\.name) == ["Work Debian"] && r.kept[0].bytes == 900 * mb + 90 && r.kept[0].date == d3, "kept machine, newest date")
        check(r.kept[0].url == docsURL.appendingPathComponent("Removed Machines/Work Debian", isDirectory: true), "kept machine url")
        check(r.exports.map(\.name) == ["Cut", "Old"], "exports; the one being written is hidden")
        check(r.exports.first { $0.name == "Cut" }?.isPartial == true && r.exports.first { $0.name == "Old" }?.isPartial == false, "stale partial flagged")
        check(r.exports.first { $0.name == "Cut" }?.url.lastPathComponent == "Cut.partial", "partial url keeps its suffix")
        check(r.inProgressBytes == 50 * mb + 60 * mb, "queued part and live export are in progress")
        let other = 2 * mb + 50 * mb + 2048 + 3 * 1024 + 10 + 4096 + 8192
        check(r.otherBytes == other, "unlisted folder, logs, Shared and stray files are other: \(r.otherBytes) vs \(other)")

        // Everything on disk is in exactly one place.
        let all = input.machines!.total + input.documents!.total
        check(r.total == all, "total \(r.total) matches the tree \(all)")
        check(r.segments.map(\.segment) == [.machines, .keptMachines, .savedSystemFiles, .downloads, .exports, .other], "segment order")
        check(r.segments.reduce(0) { $0 + $1.bytes } == r.total, "segments add up")

        // The plan: nothing checked, no machine, no download a queued install needs.
        let plan = FreeUpPlan.make(r)
        check(plan.initialSelection.isEmpty, "nothing pre-checked")
        check(plan.groups.map(\.group) == [.unfinishedDownloads, .savedSystemFiles, .keptMachines, .exports], "groups in sheet order")
        check(plan.items.count == 2 + 1 + 1 + 2, "unfinished 2, saved 1, kept 1, exports 2")
        check(!plan.items.contains { $0.id == "saved:" + diskName(console) }, "the shared download is never offered")
        check(!plan.items.contains { $0.urls.contains { $0.lastPathComponent == diskName(console) } }, "its file is in no item")
        check(!plan.items.contains { $0.id.contains(idA.uuidString) || $0.name == "Work" || $0.name == "Lab" }, "no machine in the plan")
        check(!plan.items.contains { $0.urls.contains { $0.lastPathComponent.hasPrefix("held") } }, "a queued part is in no item")
        check(!plan.canFreeUp([]) && plan.total([]) == 0, "nothing checked: button off, no total")
        check(!plan.canFreeUp(["saved:nope"]) && plan.total(["saved:nope"]) == 0, "an id outside the plan does nothing")
        let saved = "saved:" + diskName(desktop)
        check(plan.canFreeUp([saved]) && plan.total([saved]) == 352 * mb, "one saved file: its size")
        check(plan.confirmation([saved]) == nil && plan.confirmation(["unfinished:" + junk.id]) == nil, "a download needs no dialog")
        let kept = "kept:Work Debian"
        check(plan.confirmation([kept]) == .init(title: "Delete 1 kept machine?", message: "“Work Debian” is the only copy of its disk. You cannot undo this."), "kept machine dialog")
        check(plan.confirmation([saved, kept])?.title == "Delete 1 kept machine?", "a download beside a kept machine does not count in the dialog")
        check(plan.confirmation(["export:Old"])?.title == "Delete 1 export?", "an export is confirmed")
        check(plan.confirmation(["export:Cut.partial"]) == nil, "a stale partial export needs no dialog")
        check(plan.confirmation([kept, "export:Old"])?.title == "Delete 2 items?", "two kinds")
        check(plan.confirmation([kept, "export:Old"])?.message == "Some of these may be the only copy of a disk. You cannot undo this.", "two items message")
        check(plan.items.first { $0.id == "export:Cut.partial" }?.isPartial == true, "partial item flagged")
        check(plan.total([saved, kept, "export:Old"]) == 352 * mb + 900 * mb + 90 + 300 * mb, "total of a mix")

        // The queue's space rule: free space against what the queue still needs.
        var tight = input
        tight.freeBytes = 2 * gb
        tight.installNeeded = 3 * gb
        let shortPlan = FreeUpPlan.make(StorageReports.make(tight))
        check(shortPlan.shortBy == 1 * gb, "short by 1 GB")
        check(shortPlan.coversShortfall([saved]) == false && shortPlan.coversShortfall([saved, kept]) == true, "a choice covers the shortfall or not")
        check(plan.shortBy == nil && plan.coversShortfall([saved]) == nil, "no shortfall when it fits")
        var unknownFree = input
        unknownFree.freeBytes = 0
        unknownFree.installNeeded = 3 * gb
        check(FreeUpPlan.make(StorageReports.make(unknownFree)).shortBy == nil, "no free figure is not a shortfall")
        check(StorageReports.make(tight).isLow && !r.isLow, "low under 3 GB")
        // Boundary of low storage.
        for (free, low) in [(3 * gb - 1, true), (3 * gb, false), (3 * gb + 1, false), (1, true), (0, false)] as [(Int64, Bool)] {
            check(StorageReport(freeBytes: free).isLow == low, "isLow at \(free)")
        }
        // The install rule is the queue's: with nothing queued it is the unpack peak, and a queued install adds to it.
        func installImage(_ i: LinuxImage) -> InstallImage {
            InstallImage(id: i.id, name: i.name, version: i.version, kind: i.kind, diskURL: i.diskURL, diskBytes: i.diskBytes, diskSHA256: i.diskSHA256,
                         unpackedBytes: i.unpackedBytes, logicalBytes: i.logicalBytes, firmwareURL: i.firmwareURL, firmwareBytes: i.firmwareBytes, firmwareSHA256: i.firmwareSHA256)
        }
        let idle = InstallQueue()
        check(idle.spaceIfAdding(installImage(desktop), received: 0) == InstallSpace.peak(unpacked: desktop.unpackedBytes, downloadLeft: desktop.downloadBytes), "queue rule is the peak when idle")
        check(idle.spaceIfAdding(installImage(desktop), received: desktop.downloadBytes) == InstallSpace.peak(unpacked: desktop.unpackedBytes, downloadLeft: 0), "a saved file leaves only the unpack")

        // Firmware shared by two saved disks stays out of both rows; without a catalogue the firmware is other.
        var shared = base()
        let sameFirmware = image("console")
        shared.known = [desktop, sameFirmware]
        shared.machines = .dir("Machines", [.dir("Linux images", [
            .file(diskName(desktop), 300 * mb), .file(diskName(sameFirmware), 200 * mb), .file(fwName(desktop), 2 * mb)])])
        let rs = StorageReports.make(shared)
        check(rs.saved.map(\.bytes).sorted() == [200 * mb, 300 * mb], "shared firmware is in neither row")
        check(rs.saved.allSatisfy { $0.urls.count == 1 }, "a delete never takes shared firmware")
        check(rs.otherBytes == 2 * mb, "it is counted as other")
        var blind = shared
        blind.known = []
        let rb = StorageReports.make(blind)
        check(rb.saved.isEmpty && rb.unfinished.isEmpty && !FreeUpPlan.make(rb).items.contains { _ in true }, "no entry knows the files: nothing is offered")
        check(rb.otherBytes == 502 * mb, "they count as other")

        // A firmware file that a queued install needs is in progress, not offered.
        var heldFw = shared
        heldFw.held = [desktop]
        let rh = StorageReports.make(heldFw)
        check(rh.inProgressBytes == 2 * mb && rh.saved.first { $0.id == diskName(desktop) }?.inUse == true, "held firmware and disk")

        // A lone saved disk takes its firmware with it.
        var lone = base()
        lone.known = [desktop]
        lone.machines = .dir("Machines", [.dir("Linux images", [.file(diskName(desktop), 300 * mb), .file(fwName(desktop), 2 * mb)])])
        check(StorageReports.make(lone).saved.first?.bytes == 302 * mb, "a lone disk and its firmware")

        // Names that look alike do not match: a disk of another version is another file.
        var versions = base()
        versions.known = [desktop]
        versions.held = [image("desktop", version: "20261201")]
        versions.machines = .dir("Machines", [.dir("Linux images", [.file(diskName(desktop), 300 * mb), .file(diskName(image("desktop", version: "20261201")) + ".part", 5 * mb)])])
        let rv = StorageReports.make(versions)
        check(rv.saved.first?.inUse == false && rv.unfinished.isEmpty && rv.inProgressBytes == 5 * mb, "a new version is another download")

        // A ".partial" folder is the export's, but "x.partially" is not a part file name and a ".parted" file is other.
        check(StorageReports.make({ var i = base(); i.machines = .dir("Machines", [.dir("Linux images", [.file("a.part2", 7), .file("b.partial", 8)])]); return i }()).otherBytes == 15, "look-alike names are other")

        // Names are matched exactly. A version with ".part" in it is not a part of another download.
        let crafted = image("foo", version: "1.part.2"), plain = image("foo", version: "1", firmware: "cccccccccccc")
        var cr = base()
        cr.known = [crafted, plain]
        cr.held = [plain]
        cr.machines = .dir("Machines", [.dir("Linux images", [
            .file(diskName(crafted), 100 * mb), .file(diskName(plain), 50 * mb),
            .file(diskName(plain) + ".part", 7 * mb), .file(diskName(crafted) + ".part.next.12", 3 * mb),
            .file("foo-1.part.x.hvsparse.lzfse", 9 * mb), .file("foo-1.part.hvsparse.lzfse.part", 2 * mb)])])
        let rc = StorageReports.make(cr)
        check(rc.saved.first { $0.id == diskName(crafted) }?.inUse == false, "the crafted final is a saved file, not a part of foo-1")
        check(rc.saved.first { $0.id == diskName(plain) }?.inUse == true, "the held disk is in use")
        check(rc.unfinished.map(\.id) == [diskName(crafted)], "a parked part of the crafted image is its own unfinished download")
        check(rc.otherBytes == 11 * mb, "files no known image names are other: \(rc.otherBytes)")
        check(rc.inProgressBytes == 7 * mb, "the held part is in progress")
        let crPlan = FreeUpPlan.make(rc)
        check(!crPlan.items.contains { $0.urls.contains { $0.lastPathComponent.hasPrefix("foo-1.part.x") || $0.lastPathComponent == diskName(plain) } }, "unknown and held files are never offered")
        let held1 = StorageFacts(held: [plain], exporting: [])
        check(DownloadNames.belongs(diskName(plain), to: [plain]) && DownloadNames.belongs(diskName(plain) + ".part.validator", to: [plain]) && DownloadNames.belongs(diskName(plain) + ".part.next.8", to: [plain]), "held names: final, validator, parked")
        check(!DownloadNames.belongs(diskName(crafted), to: [plain]), "foo-1.part.2 is not foo-1's")
        check(!DownloadNames.belongs(diskName(plain) + ".part.next.x", to: [plain]) && !DownloadNames.belongs(diskName(plain) + ".part.next.", to: [plain]), "a parked name needs digits")
        check(FreeUpPlan.stillSafe(crPlan.items.first { $0.name == "Debian foo" }!, facts: held1), "the crafted download is safe while foo-1 is held")

        // The plan is checked again at delete time against fresh facts.
        let freshPlan = FreeUpPlan.make(r)
        let savedItem = freshPlan.items.first { $0.id == saved }!
        let unfinishedItem = freshPlan.items.first { $0.id == "unfinished:" + junk.id }!
        let exportItem = freshPlan.items.first { $0.id == "export:Cut.partial" }!
        let keptItem = freshPlan.items.first { $0.id == kept }!
        check(FreeUpPlan.stillSafe(savedItem, facts: .init()) && FreeUpPlan.stillSafe(unfinishedItem, facts: .init()) && FreeUpPlan.stillSafe(exportItem, facts: .init()), "safe with nothing held")
        check(!FreeUpPlan.stillSafe(savedItem, facts: .init(held: [desktop])), "the queue took the saved file after the scan")
        let loneItem = FreeUpPlan.make(StorageReports.make(lone)).items.first!
        check(loneItem.urls.count == 2 && !FreeUpPlan.stillSafe(loneItem, facts: .init(held: [image("other", firmware: "aaaaaaaaaaaa")])), "a queued install that needs the same firmware holds it")
        check(!FreeUpPlan.stillSafe(unfinishedItem, facts: .init(held: [image("junk", version: "1-1", firmware: "ffffffffffff")])), "a restarted download is not deleted")
        check(!FreeUpPlan.stillSafe(exportItem, facts: .init(exporting: ["Cut"])), "a new export writes into the stale .partial")
        check(FreeUpPlan.stillSafe(exportItem, facts: .init(exporting: ["Other"])), "another export does not matter")
        check(FreeUpPlan.stillSafe(keptItem, facts: .init(held: [desktop], exporting: ["Work Debian"])), "a kept machine is not a download")

        // A firmware file that another disk file might name is never offered with a disk.
        var unlisted = base()
        unlisted.known = [desktop]
        unlisted.machines = .dir("Machines", [.dir("Linux images", [.file(diskName(desktop), 300 * mb), .file(fwName(desktop), 2 * mb), .file("old-1.hvsparse.lzfse", 200 * mb)])])
        let ru = StorageReports.make(unlisted)
        check(ru.saved.first?.urls.count == 1 && ru.saved.first?.bytes == 300 * mb, "firmware stays when an unlisted disk is there")
        check(ru.otherBytes == 202 * mb, "the unlisted disk and the firmware are other")
        var unlistedPart = unlisted
        unlistedPart.machines = .dir("Machines", [.dir("Linux images", [.file(diskName(desktop), 300 * mb), .file(fwName(desktop), 2 * mb), .file("old-1.hvsparse.lzfse.part", 20 * mb)])])
        check(StorageReports.make(unlistedPart).saved.first?.urls.count == 1, "an unlisted part also keeps the firmware")
        var firmwarePart = unlisted
        firmwarePart.machines = .dir("Machines", [.dir("Linux images", [.file(diskName(desktop), 300 * mb), .file(fwName(desktop), 2 * mb), .file(fwName(desktop) + ".part", 1 * mb)])])
        check(StorageReports.make(firmwarePart).saved.first?.urls.count == 1, "a firmware part in the folder keeps the firmware")

        // Firmware that a queued install needs stays out of a saved row, and a held firmware part is not an unfinished download.
        var heldFw2 = lone
        heldFw2.held = [image("other", firmware: "aaaaaaaaaaaa")]
        let rf = StorageReports.make(heldFw2)
        check(rf.saved.first?.urls.count == 1 && rf.saved.first?.bytes == 300 * mb && rf.inProgressBytes == 2 * mb, "firmware held by another install is not offered with the disk")
        var heldPart = base()
        let fwOwner = image("other", firmware: "aaaaaaaaaaaa")
        heldPart.known = [fwOwner]
        heldPart.held = [fwOwner]
        heldPart.machines = .dir("Machines", [.dir("Linux images", [.file(fwName(fwOwner) + ".part", 1 * mb), .file(fwName(fwOwner) + ".part.validator", 1)])])
        let rp = StorageReports.make(heldPart)
        check(rp.unfinished.isEmpty && rp.inProgressBytes == 1 * mb + 1, "a held firmware part is in progress")
        // a firmware part with no owner is an unfinished download
        var freePart = heldPart
        freePart.held = []
        check(StorageReports.make(freePart).unfinished.count == 1, "a firmware part nobody holds is unfinished")

        // A version that holds ".part.next." in its text still matches only its own parked part.
        let tricky = image("foo", version: "1.part.next.5")
        check(DownloadNames.base(ofPartLike: diskName(tricky) + ".part.next.9") == diskName(tricky), "parked base is cut at the last marker")
        check(DownloadNames.belongs(diskName(tricky) + ".part.next.9", to: [tricky]) && !DownloadNames.belongs(diskName(tricky) + ".part.next.9", to: [image("foo", version: "1")]), "a parked part belongs to its own image only")

        // A deep folder is counted whole.
        var deep = StorageNode.file("disk.img", 5 * mb)
        for i in 0..<20 { deep = .dir("d\(i)", [deep]) }
        check(deep.total == 5 * mb, "fixture is deep")
        let deepDir = FileManager.default.temporaryDirectory.appendingPathComponent("deep-\(UUID().uuidString)")
        var deepURL = deepDir
        for i in 0..<20 { deepURL.appendPathComponent("d\(i)") }
        try! FileManager.default.createDirectory(at: deepURL, withIntermediateDirectories: true)
        try! Data(count: 3_000_000).write(to: deepURL.appendingPathComponent("disk.img"))
        var unread = false
        check((StorageWalk.tree(deepDir, unreadable: &unread)?.total ?? 0) >= 3_000_000, "a 21 level folder is counted to the bottom")
        try? FileManager.default.removeItem(at: deepDir)

        // The disk walk, with a sparse file: 1 GB long, almost nothing allocated.
        let tmp = FileManager.default.temporaryDirectory.appendingPathComponent("storage-\(UUID().uuidString)")
        let fm = FileManager.default
        try! fm.createDirectory(at: tmp.appendingPathComponent("Machines/M1"), withIntermediateDirectories: true)
        let sparse = tmp.appendingPathComponent("Machines/M1/disk.img")
        fm.createFile(atPath: sparse.path, contents: Data(repeating: 7, count: 64 * 1024))
        let handle = try! FileHandle(forWritingTo: sparse)
        try! handle.truncate(atOffset: UInt64(gb))
        try! handle.close()
        let logical = (try! fm.attributesOfItem(atPath: sparse.path)[.size] as! NSNumber).int64Value
        check(logical == gb, "the file is 1 GB long")
        try! Data(count: 1_000_000).write(to: tmp.appendingPathComponent("Machines/M1/full.bin"))
        try! fm.createSymbolicLink(at: tmp.appendingPathComponent("Machines/link"), withDestinationURL: URL(fileURLWithPath: "/usr"))
        var unreadable = false
        let tree = StorageWalk.tree(tmp, unreadable: &unreadable)
        check(tree != nil && !unreadable, "walk")
        let m1 = tree?.child("Machines")?.child("M1")
        check(m1?.child("disk.img")?.bytes ?? .max < 16 * mb, "a sparse disk counts what it holds, not its length: \(m1?.child("disk.img")?.bytes ?? -1)")
        check((m1?.child("full.bin")?.bytes ?? 0) >= 1_000_000, "a full file counts at least its size")
        check(tree?.child("Machines")?.child("link")?.isDirectory == false && tree?.child("Machines")?.child("link")?.total == 0, "a link is not followed")
        check(m1?.newest != nil, "dates come from the disk")
        if getuid() != 0 {
            try! fm.createDirectory(at: tmp.appendingPathComponent("locked"), withIntermediateDirectories: true)
            chmod(tmp.appendingPathComponent("locked").path, 0)
            var bad = false
            _ = StorageWalk.tree(tmp, unreadable: &bad)
            chmod(tmp.appendingPathComponent("locked").path, 0o755)
            check(bad, "an unreadable folder is reported")
        }
        check(StorageWalk.tree(tmp.appendingPathComponent("nothing here"), unreadable: &unreadable) == nil, "a missing folder is nil")

        // Removing what an item names: gone paths are not a failure.
        let victim = tmp.appendingPathComponent("Machines/M1")
        let item = FreeUpPlan.Item(id: "x", group: .exports, name: "x", bytes: 1234, date: nil, urls: [victim, tmp.appendingPathComponent("absent")], needsConfirmation: false)
        let gone = StorageWalk.remove([item], facts: .init())
        check(gone.freed == 1234 && gone.skipped.isEmpty && !fm.fileExists(atPath: victim.path), "remove frees the item and tolerates a missing path")
        // an item that is held now is left on disk
        try! fm.createDirectory(at: tmp.appendingPathComponent("Linux images"), withIntermediateDirectories: true)
        let heldFile = tmp.appendingPathComponent("Linux images").appendingPathComponent(diskName(desktop))
        try! Data(count: 10).write(to: heldFile)
        let heldItem = FreeUpPlan.Item(id: "saved:x", group: .savedSystemFiles, name: "x", bytes: 10, date: nil, urls: [heldFile], needsConfirmation: false)
        let kept2 = StorageWalk.remove([heldItem], facts: .init(held: [desktop]))
        check(kept2.freed == 0 && kept2.skipped == ["saved:x"] && fm.fileExists(atPath: heldFile.path), "a held file survives a stale plan")
        check(StorageWalk.remove([heldItem], facts: .init()).freed == 10 && !fm.fileExists(atPath: heldFile.path), "and goes when nothing holds it")
        try? fm.removeItem(at: tmp)

        // One scan at a time: a request during a scan runs once more after it, and only once.
        var gate = ReloadGate()
        check(gate.request(), "the first request starts a scan")
        check(!gate.request() && !gate.request(), "requests during a scan wait")
        check(gate.finished(), "a request came in: run again")
        check(!gate.finished() && !gate.running, "then it is idle")
        check(gate.request(), "an idle gate starts again")
        check(!gate.finished() && !gate.running && !gate.pending, "no request, no rerun")

        // Sizes: one decimal at most, a word for a figure that is not a size.
        check(SizeText.string(nil) == "Unknown", "unknown")
        check(SizeText.string(0) == "None", "a real zero")
        check(SizeText.string(4096) == "Under 1 MB", "a small file")
        check(SizeText.string(8_400_000) == "8.4 MB" && SizeText.string(352_000_000) == "352 MB", "megabytes")
        check(SizeText.string(69_020_000_000) == "69 GB" && SizeText.string(31_460_000_000) == "31.5 GB", "gigabytes, one decimal at most")
        check(SizeText.reading(0) == "Unknown" && SizeText.reading(5_500_000_000) == "5.5 GB", "a reading of zero is unknown")

        if failures > 0 { fputs("test_storage_report: \(failures) of \(checks) checks failed\n", stderr); exit(1) }
        print("test_storage_report: ok (\(checks) checks)")
    }
}
