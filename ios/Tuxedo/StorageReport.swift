// SPDX-License-Identifier: GPL-2.0-or-later
import Foundation

/// Where Tuxedo's user-visible folders sit. `Removed Machines` is made by the machine list (Keep Files); this is the one place that names it.
enum StorageLayout {
    static let removedMachinesFolder = "Removed Machines"
    static let exportsFolder = "Exports"
    static let partialSuffix = ".partial"
    static let linuxImagesFolder = LinuxDownload.folderName
}

/// One file or folder as the disk lists it. Sizes are allocated bytes, so a sparse disk counts what it holds.
struct StorageNode: Equatable {
    var name: String
    var isDirectory: Bool
    /// A file's allocated bytes. A folder's is the sum of its children (`total`).
    var bytes: Int64
    var modified: Date?
    var children: [StorageNode]

    static func file(_ name: String, _ bytes: Int64, modified: Date? = nil) -> StorageNode {
        StorageNode(name: name, isDirectory: false, bytes: bytes, modified: modified, children: [])
    }

    static func dir(_ name: String, modified: Date? = nil, _ children: [StorageNode] = []) -> StorageNode {
        StorageNode(name: name, isDirectory: true, bytes: 0, modified: modified, children: children)
    }

    var total: Int64 { bytes + children.reduce(0) { $0 + $1.total } }

    /// The newest change in the tree.
    var newest: Date? { ([modified] + children.map(\.newest)).compactMap { $0 }.max() }

    func child(_ name: String) -> StorageNode? { children.first { $0.name == name } }
}

/// What the app knows besides the disk: the machine records, the queue, the catalogue, the free space.
struct StorageInput {
    struct MachineFact: Equatable {
        var id: UUID
        var name: String
        /// Its install has not ended.
        var installing: Bool
    }

    /// Application Support/Machines.
    var machinesURL: URL
    var machines: StorageNode?
    /// Documents.
    var documentsURL: URL
    var documents: StorageNode?
    var records: [MachineFact] = []
    /// Images the install queue still wants: its files are in use. Any phase but done and cancelled.
    var held: [LinuxImage] = []
    /// The catalogue (fresh or saved), for names. May be empty.
    var known: [LinuxImage] = []
    /// Folder names in Exports that an export is writing now.
    var exporting: Set<String> = []
    var freeBytes: Int64 = 0
    /// `InstallQueue.spaceStillNeeded`.
    var installNeeded: Int64 = 0
    /// Some folder could not be read.
    var unreadable = false
}

/// What Tuxedo keeps on the device. Pure: a file listing in, a report out.
struct StorageReport: Equatable {
    struct Machine: Equatable, Identifiable {
        var id: UUID
        var name: String
        var bytes: Int64
        var installing: Bool
    }

    struct KeptMachine: Equatable, Identifiable {
        var name: String
        var bytes: Int64
        var date: Date?
        var url: URL
        var id: String { name }
    }

    /// A finished download in the Linux images folder. `inUse`: a queued install still needs it.
    struct SavedSystem: Equatable, Identifiable {
        var id: String
        var name: String
        var bytes: Int64
        var date: Date?
        var inUse: Bool
        var urls: [URL]
        var image: LinuxImage?
    }

    /// Part files of a download that no queued install owns.
    struct Unfinished: Equatable, Identifiable {
        var id: String
        var name: String
        var bytes: Int64
        var date: Date?
        var urls: [URL]
        /// Known from the catalogue: Resume can start it again.
        var image: LinuxImage?
    }

    struct Export: Equatable, Identifiable {
        var name: String
        var bytes: Int64
        var date: Date?
        var url: URL
        /// A cut-short export (`.partial`) that nothing is writing.
        var isPartial: Bool
        var id: String { name + (isPartial ? StorageLayout.partialSuffix : "") }
    }

    var machines: [Machine] = []
    var kept: [KeptMachine] = []
    var saved: [SavedSystem] = []
    var unfinished: [Unfinished] = []
    var exports: [Export] = []
    /// Downloads and exports that are under way, and the firmware they need.
    var inProgressBytes: Int64 = 0
    /// Folders and files that are none of the above (unlisted machine folders, logs, Shared). Never offered for deletion.
    var otherBytes: Int64 = 0
    var freeBytes: Int64 = 0
    var installNeeded: Int64 = 0
    var unreadable = false

    var machinesBytes: Int64 { machines.reduce(0) { $0 + $1.bytes } }
    var keptBytes: Int64 { kept.reduce(0) { $0 + $1.bytes } }
    var savedBytes: Int64 { saved.reduce(0) { $0 + $1.bytes } }
    var unfinishedBytes: Int64 { unfinished.reduce(0) { $0 + $1.bytes } }
    var exportsBytes: Int64 { exports.reduce(0) { $0 + $1.bytes } }

    /// What Tuxedo uses.
    var total: Int64 { machinesBytes + keptBytes + savedBytes + unfinishedBytes + exportsBytes + inProgressBytes + otherBytes }

    /// Nothing at all on disk.
    var isEmpty: Bool { total == 0 && machines.isEmpty && kept.isEmpty && saved.isEmpty && unfinished.isEmpty && exports.isEmpty }

    enum Segment: String, CaseIterable { case machines, keptMachines, savedSystemFiles, downloads, exports, other }

    /// The bar: each segment with bytes in it, in this order.
    var segments: [(segment: Segment, bytes: Int64)] {
        [(.machines, machinesBytes), (.keptMachines, keptBytes), (.savedSystemFiles, savedBytes),
         (.downloads, unfinishedBytes + inProgressBytes), (.exports, exportsBytes), (.other, otherBytes)].filter { $0.1 > 0 }
    }

    /// Engine reserve (2 GB) and the least memory a machine gets (1 GB): under this, a machine cannot start.
    static let lowStorageBytes: Int64 = 3 << 30

    /// A known free figure under the start rule. No figure is not low.
    var isLow: Bool { freeBytes > 0 && freeBytes < Self.lowStorageBytes }

    /// How short the queue is of space now, by the install rule; nil when it fits or no figure is known.
    var installShortBy: Int64? { InstallSpace.shortBy(needed: installNeeded, free: freeBytes) }

    /// Whether one more install of this image fits: what is left to download, the decoded file and the disk together, and the margin.
    func installVerdict(_ image: LinuxImage, alreadyDownloaded: Int64 = 0) -> InstallSpace.Verdict {
        InstallSpace.verdict(needed: InstallSpace.peak(unpacked: image.unpackedBytes, downloadLeft: image.downloadBytes - alreadyDownloaded), free: freeBytes)
    }

    /// Something a person may free: what a plan can list.
    var hasFreeable: Bool { !saved.filter { !$0.inUse }.isEmpty || !unfinished.isEmpty || !kept.isEmpty || !exports.isEmpty }
}

enum StorageReports {
    /// The report for a file listing. Files by name (the installer's names); nothing is guessed from a size.
    static func make(_ input: StorageInput) -> StorageReport {
        var r = StorageReport()
        r.freeBytes = input.freeBytes
        r.installNeeded = input.installNeeded
        r.unreadable = input.unreadable
        machinesPart(input, &r)
        documentsPart(input, &r)
        r.machines.sort { $0.name.localizedCaseInsensitiveCompare($1.name) == .orderedAscending }
        r.kept.sort { $0.name.localizedCaseInsensitiveCompare($1.name) == .orderedAscending }
        r.saved.sort { $0.name.localizedCaseInsensitiveCompare($1.name) == .orderedAscending }
        r.unfinished.sort { $0.name.localizedCaseInsensitiveCompare($1.name) == .orderedAscending }
        r.exports.sort { $0.name.localizedCaseInsensitiveCompare($1.name) == .orderedAscending }
        return r
    }

    // MARK: Application Support/Machines

    private static func machinesPart(_ input: StorageInput, _ r: inout StorageReport) {
        let byFolder = Dictionary(input.records.map { ($0.id.uuidString, $0) }, uniquingKeysWith: { a, _ in a })
        var seen = Set<String>()
        for node in input.machines?.children ?? [] {
            if node.name == StorageLayout.linuxImagesFolder, node.isDirectory {
                downloadsPart(node, input, &r)
            } else if node.isDirectory, let fact = byFolder[node.name.uppercased()] ?? byFolder[node.name] {
                seen.insert(fact.id.uuidString)
                r.machines.append(.init(id: fact.id, name: fact.name, bytes: node.total, installing: fact.installing))
            } else {
                r.otherBytes += node.total
            }
        }
        // a record with no folder yet still gets its row
        for fact in input.records where !seen.contains(fact.id.uuidString) {
            r.machines.append(.init(id: fact.id, name: fact.name, bytes: 0, installing: fact.installing))
        }
    }

    /// File names of one entry, as the installer writes them.
    private static func names(_ image: LinuxImage) -> (disk: String, firmware: String) {
        let f = LinuxDownload.files(image, in: URL(fileURLWithPath: "/"))
        return (f.disk.lastPathComponent, f.firmware.lastPathComponent)
    }

    private static let diskSuffix = ".hvsparse.lzfse"

    /// The name a part file is for: everything before ".part".
    private static func partBase(_ name: String) -> String? {
        guard let range = name.range(of: ".part") else { return nil }
        let rest = name[range.upperBound...]
        guard rest.isEmpty || rest.hasPrefix(".") else { return nil } // .part, .part.validator, .part.next.N
        return String(name[..<range.lowerBound])
    }

    private static func downloadsPart(_ folder: StorageNode, _ input: StorageInput, _ r: inout StorageReport) {
        let dir = input.machinesURL.appendingPathComponent(StorageLayout.linuxImagesFolder, isDirectory: true)
        let heldNames = input.held.map(names)
        let heldDisks = Set(heldNames.map(\.disk)), heldFirmware = Set(heldNames.map(\.firmware))
        let knownByDisk = Dictionary(input.known.map { (names($0).disk, $0) }, uniquingKeysWith: { a, _ in a })

        var finalDisks: [StorageNode] = []
        var firmware: [String: StorageNode] = [:]
        var parts: [String: [StorageNode]] = [:]
        for file in folder.children where !file.isDirectory {
            if let base = partBase(file.name) {
                parts[base, default: []].append(file)
            } else if file.name.hasSuffix(diskSuffix) {
                finalDisks.append(file)
            } else if file.name.hasPrefix("u-boot-"), file.name.hasSuffix(".bin") {
                firmware[file.name] = file
            } else {
                r.otherBytes += file.total
            }
        }
        for sub in folder.children where sub.isDirectory { r.otherBytes += sub.total }

        // Who needs each firmware file: a saved disk of a known entry, or a queued install.
        var claimed = Set<String>()
        for disk in finalDisks.sorted(by: { $0.name < $1.name }) {
            let image = knownByDisk[disk.name]
            let inUse = heldDisks.contains(disk.name)
            var bytes = disk.total
            var urls = [dir.appendingPathComponent(disk.name)]
            if let image {
                let fw = names(image).firmware
                let sharers = finalDisks.filter { knownByDisk[$0.name].map { names($0).firmware } == fw }
                if let file = firmware[fw], !heldFirmware.contains(fw), sharers.count == 1 {
                    bytes += file.total
                    urls.append(dir.appendingPathComponent(fw))
                    claimed.insert(fw)
                }
            }
            r.saved.append(.init(id: disk.name, name: image?.name ?? stem(disk.name), bytes: bytes, date: disk.modified,
                                 inUse: inUse, urls: urls, image: image))
        }
        // firmware no saved row owns alone: shared, held, or of no known entry
        for (name, file) in firmware.sorted(by: { $0.key < $1.key }) where !claimed.contains(name) {
            if heldFirmware.contains(name) { r.inProgressBytes += file.total } else { r.otherBytes += file.total }
        }

        for (base, group) in parts.sorted(by: { $0.key < $1.key }) {
            let bytes = group.reduce(0) { $0 + $1.total }
            if heldDisks.contains(base) || heldFirmware.contains(base) {
                r.inProgressBytes += bytes // it shows on its machine's row
                continue
            }
            let image = knownByDisk[base]
            r.unfinished.append(.init(id: base, name: image?.name ?? stem(base), bytes: bytes, date: group.compactMap(\.modified).max(),
                                      urls: group.map { dir.appendingPathComponent($0.name) }.sorted { $0.path < $1.path }, image: image))
        }
    }

    /// "debian-console-20261115.hvsparse.lzfse" shows as "debian-console-20261115".
    private static func stem(_ name: String) -> String {
        name.hasSuffix(diskSuffix) ? String(name.dropLast(diskSuffix.count)) : name
    }

    // MARK: Documents

    private static func documentsPart(_ input: StorageInput, _ r: inout StorageReport) {
        for node in input.documents?.children ?? [] {
            if node.name == StorageLayout.removedMachinesFolder, node.isDirectory {
                for folder in node.children {
                    if folder.isDirectory {
                        r.kept.append(.init(name: folder.name, bytes: folder.total, date: folder.newest ?? folder.modified,
                                            url: input.documentsURL.appendingPathComponent(node.name).appendingPathComponent(folder.name, isDirectory: true)))
                    } else {
                        r.otherBytes += folder.total
                    }
                }
            } else if node.name == StorageLayout.exportsFolder, node.isDirectory {
                for folder in node.children {
                    guard folder.isDirectory else { r.otherBytes += folder.total; continue }
                    let partial = folder.name.hasSuffix(StorageLayout.partialSuffix)
                    if input.exporting.contains(folder.name) || (partial && input.exporting.contains(String(folder.name.dropLast(StorageLayout.partialSuffix.count)))) {
                        r.inProgressBytes += folder.total
                        continue
                    }
                    let shown = partial ? String(folder.name.dropLast(StorageLayout.partialSuffix.count)) : folder.name
                    r.exports.append(.init(name: shown, bytes: folder.total, date: folder.newest ?? folder.modified,
                                           url: input.documentsURL.appendingPathComponent(node.name).appendingPathComponent(folder.name, isDirectory: true),
                                           isPartial: partial))
                }
            } else {
                r.otherBytes += node.total
            }
        }
    }
}

// MARK: The disk walk (thin adapter, no UI)

enum StorageWalk {
    /// The tree under a folder, by allocated size (`totalFileAllocatedSize`, so a sparse disk counts what it holds).
    /// A link is not followed. `unreadable` is set when a folder could not be listed. Call it off the main thread.
    nonisolated static func tree(_ url: URL, unreadable: inout Bool, depth: Int = 8) -> StorageNode? {
        let keys: Set<URLResourceKey> = [.isDirectoryKey, .isSymbolicLinkKey, .totalFileAllocatedSizeKey, .fileAllocatedSizeKey, .contentModificationDateKey]
        guard let values = try? url.resourceValues(forKeys: keys) else { return nil }
        let name = url.lastPathComponent
        if values.isSymbolicLink == true { return .file(name, 0, modified: values.contentModificationDate) }
        guard values.isDirectory == true else {
            let size = values.totalFileAllocatedSize ?? values.fileAllocatedSize ?? 0
            return .file(name, Int64(size), modified: values.contentModificationDate)
        }
        guard depth > 0 else { return .dir(name, modified: values.contentModificationDate) }
        guard let names = try? FileManager.default.contentsOfDirectory(atPath: url.path) else {
            unreadable = true
            return .dir(name, modified: values.contentModificationDate)
        }
        let children = names.sorted().compactMap { tree(url.appendingPathComponent($0), unreadable: &unreadable, depth: depth - 1) }
        return .dir(name, modified: values.contentModificationDate, children)
    }

    /// Both roots in one pass, off the main thread.
    nonisolated static func scan(machines: URL, documents: URL) async -> (machines: StorageNode?, documents: StorageNode?, unreadable: Bool) {
        await Task.detached(priority: .utility) {
            var unreadable = false
            let m = tree(machines, unreadable: &unreadable)
            let d = tree(documents, unreadable: &unreadable)
            return (m, d, unreadable)
        }.value
    }

    /// Removes what plan items name. A path that is already gone is not a failure; returns the bytes that went.
    @discardableResult
    nonisolated static func remove(_ items: [FreeUpPlan.Item]) -> Int64 {
        var freed: Int64 = 0
        for item in items {
            var gone = true
            for url in item.urls where FileManager.default.fileExists(atPath: url.path) {
                do { try FileManager.default.removeItem(at: url) } catch { gone = false }
            }
            if gone { freed += item.bytes }
        }
        return freed
    }
}
