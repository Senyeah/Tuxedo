// SPDX-License-Identifier: GPL-2.0-or-later
import Foundation

/// machines.json and its backup. A list that cannot be read is never overwritten by an empty one:
/// the backup stands in, the damaged file is copied aside before the first save, and a bad record is kept as it was.
/// Pure file work (no UIKit); Machines owns the instance.
final class MachineListStore {
    enum Source: Equatable {
        case none        // no list and no backup: a first launch
        case list        // machines.json read (some records may be bad)
        case backup      // machines.json was damaged or gone, machines.json.bak stood in
        case unreadable  // neither could be read
    }

    struct Loaded: Equatable {
        var read: ListRead
        var source: Source
    }

    let root: URL
    var listURL: URL { root.appendingPathComponent("machines.json") }
    var backupURL: URL { root.appendingPathComponent("machines.json.bak") }

    /// The file in machines.json is damaged and no copy of it exists yet.
    private var damagedPending = false

    init(root: URL) { self.root = root }

    func load() -> Loaded {
        let fm = FileManager.default
        let listExists = fm.fileExists(atPath: listURL.path)
        if listExists, let data = try? Data(contentsOf: listURL), let read = MachineList.read(data) {
            return Loaded(read: read, source: .list)
        }
        if let data = try? Data(contentsOf: backupURL), let read = MachineList.read(data) {
            damagedPending = listExists
            return Loaded(read: read, source: .backup)
        }
        damagedPending = listExists
        return Loaded(read: ListRead(machines: [], unreadable: []), source: listExists ? .unreadable : .none)
    }

    /// False when nothing was written: an empty save over a list that could not be read.
    @discardableResult
    func save(_ machines: [VirtualMachine], keeping unreadable: [RawRecord] = []) -> Bool {
        if damagedPending && machines.isEmpty && unreadable.isEmpty { return false }
        let fm = FileManager.default
        try? fm.createDirectory(at: root, withIntermediateDirectories: true)
        if damagedPending {
            guard (try? fm.copyItem(at: listURL, to: freshDamagedURL())) != nil else { return false }
            damagedPending = false
        }
        guard let encoded = try? JSONEncoder().encode(machines) else { return false }
        var data = encoded
        if !unreadable.isEmpty {
            data = Data(encoded.dropLast()) // the closing bracket
            if !machines.isEmpty { data.append(Data(",".utf8)) }
            data.append(unreadable.map(\.data).reduce(into: Data()) { all, raw in
                if !all.isEmpty { all.append(Data(",".utf8)) }
                all.append(raw)
            })
            data.append(Data("]".utf8))
        }
        do { try data.write(to: listURL, options: .atomic) } catch { return false }
        try? data.write(to: backupURL, options: .atomic) // each good save
        return true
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
        /// Folders this app started and did not finish.
        var removable: [URL] = []
        var kept: [URL] = []
    }

    /// The machine folders that the list does not name. `known`: ids in the list. `badRecordIDs`: ids of records that did
    /// not decode; their folders may be recovered, never removed.
    static func rescan(root: URL, known: Set<UUID>, badRecordIDs: Set<UUID> = [], defaultRAMMB: Int) -> Rescan {
        var result = Rescan()
        let items = (try? FileManager.default.contentsOfDirectory(at: root, includingPropertiesForKeys: nil)) ?? []
        for item in items.sorted(by: { $0.lastPathComponent < $1.lastPathComponent }) {
            guard let id = UUID(uuidString: item.lastPathComponent), !known.contains(id) else { continue }
            switch MachineList.leftover(id: id, folder: item, defaultRAMMB: defaultRAMMB) {
            case .recover(let machine): result.recovered.append(machine)
            case .remove: if badRecordIDs.contains(id) { result.kept.append(item) } else { result.removable.append(item) }
            case .keep: result.kept.append(item)
            }
        }
        return result
    }
}
