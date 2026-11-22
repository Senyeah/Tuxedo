// SPDX-License-Identifier: GPL-2.0-or-later
import Foundation

/// machines.json and its backup. Pure file work (no UIKit); Machines owns the instance.
final class MachineListStore {
    enum Source: Equatable {
        case none        // no list and no backup: a first launch
        case list        // machines.json read (some records may be bad)
        case backup      // machines.json was damaged or gone, machines.json.bak stood in
        case unreadable  // damaged, and no backup
        case locked      // cannot be read now (protected data, permission): try again later
    }

    struct Loaded: Equatable {
        var read: ListRead
        var source: Source
    }

    enum Saved: Equatable {
        case saved
        case refusedUnread          // the list was not read in this launch
        case refusedLoss([UUID])    // it would drop records the file holds
        case failed
        var ok: Bool { self == .saved }

        /// What a screen may say; never the enum text.
        var problem: SaveProblem? {
            switch self {
            case .saved: return nil
            case .refusedUnread: return .listNotRead
            case .refusedLoss(let ids): return .wouldLoseRecords(ids.count)
            case .failed: return .writeFailed
            }
        }
    }

    enum Read { case data(Data), missing, blocked }

    let root: URL
    var listURL: URL { root.appendingPathComponent("machines.json") }
    var backupURL: URL { root.appendingPathComponent("machines.json.bak") }

    private let reader: (URL) throws -> Data
    /// The list was read, or there was none: saving is allowed.
    private(set) var trusted = false
    var needsReload: Bool { !trusted }
    private var damagedPending = false
    private var pendingRemovals: Set<UUID> = []
    /// The last save could not write machines.json.bak (the main save went through).
    private(set) var backupFailed = false
    var beforeFormat2URL: URL { root.appendingPathComponent("machines.json.before-format2") }

    init(root: URL, reader: @escaping (URL) throws -> Data = { try Data(contentsOf: $0) }) {
        self.root = root
        self.reader = reader
    }

    func read(_ url: URL) -> Read {
        do { return .data(try reader(url)) } catch {
            let e = error as NSError
            if e.domain == NSCocoaErrorDomain && (e.code == NSFileReadNoSuchFileError || e.code == NSFileNoSuchFileError) { return .missing }
            if e.domain == NSPOSIXErrorDomain && e.code == Int(ENOENT) { return .missing }
            return .blocked // permission, protected data, a failing disk: not the same as damaged
        }
    }

    func load() -> Loaded {
        let empty = ListRead(machines: [], unreadable: [])
        let list = read(listURL)
        if case .blocked = list { trusted = false; return Loaded(read: empty, source: .locked) }
        if case .data(let data) = list, let parsed = MachineList.read(data) {
            trusted = true
            damagedPending = false
            return Loaded(read: parsed, source: .list)
        }
        var damaged = false
        if case .data = list { damaged = true }
        switch read(backupURL) {
        case .blocked:
            trusted = false
            return Loaded(read: empty, source: .locked)
        case .data(let data):
            if let parsed = MachineList.read(data) {
                trusted = true
                damagedPending = damaged
                return Loaded(read: parsed, source: .backup)
            }
        case .missing: break
        }
        damagedPending = damaged
        trusted = !damaged
        return Loaded(read: empty, source: damaged ? .unreadable : .none)
    }

    /// A rescan found the machines in their folders: the damaged file is copied aside at the next save, and saving is allowed.
    func acceptRescan() {
        if damagedPending { trusted = true }
    }

    /// These ids leave the file at the next successful save.
    func willRemove(_ ids: [UUID]) { pendingRemovals.formUnion(ids) }

    /// A Remove that failed: these ids stay in the list, and the loss rule covers them again.
    func cancelRemoval(_ ids: [UUID]) { pendingRemovals.subtract(ids) }

    /// The file was replaced from outside: what is on disk and not in memory joins memory (memory wins by id).
    /// Records that were removed on purpose do not come back. nil when the file cannot be parsed now.
    func reconcile(_ machines: [VirtualMachine], keeping unreadable: [RawRecord]) -> (machines: [VirtualMachine], unreadable: [RawRecord])? {
        guard case .data(let data) = read(listURL), let disk = MachineList.read(data) else { return nil }
        let have = Set(machines.map(\.id)).union(unreadable.compactMap(\.id))
        let extra = disk.machines.filter { !have.contains($0.id) && !pendingRemovals.contains($0.id) }
        let extraRaw = disk.unreadable.filter { r in r.id.map { !have.contains($0) && !pendingRemovals.contains($0) } ?? !unreadable.contains(r) }
        return (machines + extra, unreadable + extraRaw)
    }

    /// The record keys this build knows; others on disk are kept.
    static let knownKeys: Set<String> = Set(Mirror(reflecting: VirtualMachine(name: "", ramMB: 0, diskBytes: 0)).children.compactMap(\.label))

    @discardableResult
    func save(_ machines: [VirtualMachine], keeping unreadable: [RawRecord] = []) -> Saved {
        guard trusted else { return .refusedUnread }
        if damagedPending && machines.isEmpty && unreadable.isEmpty { return .refusedUnread }
        let fm = FileManager.default
        var oldObjects: [[String: Any]] = []
        var oldData: Data?
        var oldIDs: Set<UUID> = []
        var damagedNow = false
        var firstWrite = false
        switch read(listURL) {
        case .blocked: return .refusedUnread // cannot check what is there
        case .missing: break
        case .data(let data):
            firstWrite = !fm.fileExists(atPath: beforeFormat2URL.path)
            if let parsed = MachineList.read(data), !damagedPending {
                oldData = data
                oldIDs = Set(parsed.machines.map(\.id)).union(parsed.unreadable.compactMap(\.id))
                oldObjects = ((try? JSONSerialization.jsonObject(with: data)) as? [Any])?.compactMap { $0 as? [String: Any] } ?? []
            } else if !damagedPending {
                damagedNow = true // it was good when read and is damaged now
                if machines.isEmpty && unreadable.isEmpty { return .refusedUnread }
            }
        }
        let written = Set(machines.map(\.id)).union(unreadable.compactMap(\.id))
        let lost = oldIDs.subtracting(written).subtracting(pendingRemovals)
        if !lost.isEmpty { return .refusedLoss(lost.sorted { $0.uuidString < $1.uuidString }) }

        try? fm.createDirectory(at: root, withIntermediateDirectories: true)
        if firstWrite, !fm.fileExists(atPath: beforeFormat2URL.path), (try? fm.copyItem(at: listURL, to: beforeFormat2URL)) == nil { return .failed }
        if damagedNow {
            guard (try? fm.copyItem(at: listURL, to: freshDamagedURL())) != nil else { return .failed }
        }
        if damagedPending {
            guard (try? fm.copyItem(at: listURL, to: freshDamagedURL())) != nil || !fm.fileExists(atPath: listURL.path) else { return .failed }
            damagedPending = false
        }
        var byID: [String: [String: Any]] = [:]
        for o in oldObjects { if let id = o["id"] as? String { byID[id.uppercased()] = o } }
        var objects: [Any] = []
        for m in machines {
            guard let encoded = try? JSONEncoder().encode(m), var o = (try? JSONSerialization.jsonObject(with: encoded)) as? [String: Any] else { return .failed }
            if let old = byID[m.id.uuidString.uppercased()] { for (k, v) in old where !Self.knownKeys.contains(k) && o[k] == nil { o[k] = v } }
            objects.append(o)
        }
        for raw in unreadable {
            if let o = try? JSONSerialization.jsonObject(with: raw.data, options: .fragmentsAllowed) { objects.append(o) }
        }
        guard let data = try? JSONSerialization.data(withJSONObject: objects) else { return .failed }
        backupFailed = false
        if let oldData { // the backup is the previous good file
            do { try oldData.write(to: backupURL, options: .atomic) } catch { backupFailed = true }
        }
        do { try data.write(to: listURL, options: .atomic) } catch { return .failed }
        pendingRemovals.removeAll()
        return .saved
    }

    private func freshDamagedURL() -> URL {
        let fm = FileManager.default
        var url = root.appendingPathComponent("machines.json.damaged")
        var n = 2
        while fm.fileExists(atPath: url.path) {
            url = root.appendingPathComponent("machines.json.damaged-\(n)")
            n += 1
        }
        return url
    }

    struct Rescan: Equatable {
        /// Folders that finished installing and were never listed, or whose record is bad.
        var recovered: [VirtualMachine] = []
        /// Folders a job of this app was filling, with nothing worth keeping.
        var removable: [URL] = []
        /// Everything else, with the folders that hold a real disk apart.
        var kept: [URL] = []
        var keptWithDisk: [URL] = []
    }

    /// The machine folders the list does not name; `skip` holds jobs in flight, `badRecordIDs` records that did not decode.
    static func rescan(root: URL, known: Set<UUID>, skip: Set<UUID> = [], badRecordIDs: Set<UUID> = [], defaultRAMMB: Int) -> Rescan {
        var result = Rescan()
        let items = (try? FileManager.default.contentsOfDirectory(at: root, includingPropertiesForKeys: nil)) ?? []
        for item in items.sorted(by: { $0.lastPathComponent < $1.lastPathComponent }) {
            guard let id = UUID(uuidString: item.lastPathComponent), !known.contains(id), !skip.contains(id) else { continue }
            let (facts, machine) = MachineList.facts(id: id, folder: item, defaultRAMMB: defaultRAMMB)
            switch LaunchCleanup.decide(facts) {
            case .recover: if let machine { result.recovered.append(machine) }
            case .remove:
                if badRecordIDs.contains(id) { result.kept.append(item) } else { result.removable.append(item) }
            case .keep:
                result.kept.append(item)
                if facts.diskBytes >= LaunchCleanup.trivialBytes { result.keptWithDisk.append(item) }
            }
        }
        return result
    }
}
