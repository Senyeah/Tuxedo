// SPDX-License-Identifier: GPL-2.0-or-later
import Foundation
import UIKit

extension VirtualMachine {
    var screen: (width: Int, height: Int) { (screenWidth ?? 1920, screenHeight ?? 1080) }
    /// A phone's machine with no chosen size takes the phone's safe area at scale 2; rotation changes it.
    var followsPhoneScreen: Bool { !Device.isPad && screenWidth == nil }
    var aspect: CGFloat { CGFloat(screen.width) / CGFloat(screen.height) }
}

/// How much RAM a machine gets. The engine first asks the kernel to leave it out of Tuxedo's footprint,
/// which is allowed once a debugger has attached (how JIT is turned on). If that is refused it uses
/// a file beside the disk: iOS's memory limit does not count a mapped file's pages either.
enum GuestMemory {
    /// The engine's room rule (GuestMemoryRule) with this device's largest mapping.
    static func plan(_ machine: VirtualMachine, free: Int64) -> GuestMemoryRule.Plan {
        GuestMemoryRule.plan(askedMB: machine.ramMB, free: free, largestMappingMB: tux_largest_mapping_mb())
    }

    /// Points the engine at the file (it is unlinked as soon as it is open) and returns the size that fits.
    static func prepare(_ machine: VirtualMachine) -> UInt64 {
        let file = machine.directory.appendingPathComponent("ram.tmp")
        setenv("HV_RAM_FILE", file.path, 1)
        let free = (try? machine.directory.resourceValues(forKeys: [.volumeAvailableCapacityForImportantUsageKey]))?
            .volumeAvailableCapacityForImportantUsage ?? 0
        let plan = plan(machine, free: free)
        TuxLog.log("session", "guest RAM \(plan.ramMB) MB (asked \(machine.ramMB), disk room \(plan.storageRoomMB), mapping room \(plan.mappingRoomMB))")
        return plan.ramMB
    }
}

/// The swap disk's file goes beside the disk. The engine unlinks it at once, so it goes away with the machine's run.
enum SwapDisk {
    static func freeBytes(_ machine: VirtualMachine) -> Int64 {
        (try? machine.directory.resourceValues(forKeys: [.volumeAvailableCapacityForImportantUsageKey]))?
            .volumeAvailableCapacityForImportantUsage ?? 0
    }

    /// Before a boot: the engine's settings, or none when the machine has no swap disk.
    static func prepare(_ machine: VirtualMachine, ramMB: UInt64) {
        let mb = machine.swapDisk == true ? SwapDiskRule.maxMB(free: freeBytes(machine), ramMB: ramMB) : 0
        guard mb > 0 else {
            unsetenv("HV_SWAP_FILE")
            unsetenv("HV_SWAP_MB")
            if machine.swapDisk == true { TuxLog.log("session", "swap disk: no room in storage") }
            return
        }
        setenv("HV_SWAP_FILE", machine.directory.appendingPathComponent("swap.tmp").path, 1)
        setenv("HV_SWAP_MB", String(mb), 1)
        TuxLog.log("session", "swap disk: at most \(mb) MB of storage")
    }

    /// What the wizard can promise: the running disk, or what a start would get now.
    static func estimateMB(_ machine: VirtualMachine?) -> UInt64 {
        let running = tux_vm_swap_mb()
        if running > 0 { return running }
        guard let machine else { // no machine: the app's storage, with no guest RAM
            let free = (try? URL(fileURLWithPath: NSHomeDirectory()).resourceValues(forKeys: [.volumeAvailableCapacityForImportantUsageKey]))?
                .volumeAvailableCapacityForImportantUsage ?? 0
            return SwapDiskRule.maxMB(free: free, ramMB: 0)
        }
        return SwapDiskRule.maxMB(free: freeBytes(machine), ramMB: UInt64(max(machine.ramMB, 0)))
    }
}

extension MachineGuard.Refusal {
    /// For the present screens, which show `lastError` until the new ones replace them.
    var message: String {
        switch self {
        case .installing: return "This machine is still installing."
        case .sessionNotOff: return "Shut down this machine first."
        case .firstStartPending: return "Finish setting up this machine first."
        case .busy: return "Wait until the other job on this machine ends."
        }
    }
}

@MainActor
final class Machines: ObservableObject {
    static let shared = Machines()

    /// Whole machines; one that still installs is in `installing`.
    @Published private(set) var all: [VirtualMachine] = []
    @Published private(set) var installing: [VirtualMachine] = []
    /// Listed, and the disk file is gone. The record stays; the present screens do not list it.
    @Published private(set) var missingDisk: [VirtualMachine] = []
    @Published private(set) var importing: String?
    /// The last error for the present screens. The new screens use `notices` and each machine's `issue`.
    @Published var lastError: String?
    @Published private(set) var notices = NoticeList()
    /// Records of machines.json that did not decode: kept as they were in every save.
    @Published private(set) var unreadableRecords: [RawRecord] = []
    @Published private(set) var listSource = MachineListStore.Source.none
    /// The jobs that hold a machine's disk (export, duplicate; a duplicate holds its new id too).
    @Published private(set) var jobs: [UUID: MachineJob] = [:]

    /// An exported folder's disk is disk.img, or disk.img.hvsparse (the export packs it); the rest is MachineFolder.required.
    static let packedDisk = "disk.img.hvsparse"

    nonisolated static func hasDisk(_ folder: URL) -> Bool {
        let fm = FileManager.default
        return fm.fileExists(atPath: folder.appendingPathComponent("disk.img").path)
            || fm.fileExists(atPath: folder.appendingPathComponent(packedDisk).path)
    }

    @Published private(set) var unpacked: Double = 0
    /// While a machine is being exported: its name and how far along.
    @Published private(set) var exporting: String?
    /// The machine of `exporting` and `lastExport`.
    private(set) var exportID: UUID?
    @Published private(set) var exported: Double = 0
    /// The last finished export, ready to be moved out of Tuxedo.
    @Published var lastExport: URL?

    private let duplicateCancel = JobCancel()
    private var board = JobBoard() { didSet { jobs = board.jobs } }
    private var exportToken: UUID?
    private var packing = false
    private var cleanedUp = false
    /// The last start that was refused, for a screen to show. Cleared by a start that is allowed.
    @Published private(set) var lastStartRefusal: StartRefusal?

    struct StartRefusal: Equatable {
        var machine: UUID
        var refusal: MachineGuard.Refusal
    }
    private var reportedFolders: Set<String> = []
    private let store = MachineListStore(root: MachinePaths.root)

    private init() {
        ingest(store.load(), merging: [])
        removeLeftovers()
        recheckDisks()
        let center = NotificationCenter.default
        for name in [UIApplication.protectedDataDidBecomeAvailableNotification, UIApplication.didBecomeActiveNotification] {
            center.addObserver(forName: name, object: nil, queue: .main) { [weak self] _ in Task { @MainActor in self?.refresh() } }
        }
    }

    // MARK: Reading the list

    /// Puts a read list in memory. `memory`: machines made before the list could be read; they join it.
    private func ingest(_ loaded: MachineListStore.Loaded, merging memory: [VirtualMachine]) {
        listSource = loaded.source
        guard loaded.source != .locked else { TuxLog.log("machines", "machines.json cannot be read now: it is tried again"); return }
        unreadableRecords = loaded.read.unreadable
        let extra = memory.filter { m in !loaded.read.machines.contains { $0.id == m.id } }
        let parts = MachineList.partition(loaded.read.machines + extra)
        all = parts.whole
        installing = parts.installing
        missingDisk = parts.missingDisk
        for kind in [MachineNotice.Kind.listUnreadable, .listRestored, .recordUnreadable] { notices.first(kind).map { notices.remove($0.id) } }
        switch loaded.source {
        case .unreadable:
            TuxLog.log("machines", "machines.json is damaged and there is no backup")
            notices.post(MachineNotice(kind: .listUnreadable))
        case .backup:
            TuxLog.log("machines", "machines.json could not be read: the backup was used")
            notices.post(MachineNotice(kind: .listRestored))
        case .list, .none, .locked: break
        }
        if !unreadableRecords.isEmpty {
            TuxLog.log("machines", "\(unreadableRecords.count) records of machines.json could not be read: kept as they are")
            notices.post(MachineNotice(kind: .recordUnreadable, count: unreadableRecords.count))
        }
        if !extra.isEmpty { persist() }
    }

    /// After unlock and when the app is active: a list that could not be read is read again; missing disks are looked for.
    func refresh() {
        if store.needsReload { ingest(store.load(), merging: all + installing + missingDisk) }
        if !cleanedUp { removeLeftovers() } // the launch pass, once the list could be read
        recheckDisks()
    }

    /// A disk that came back: its machine is whole again.
    private func recheckDisks() {
        let back = missingDisk.filter { FileManager.default.fileExists(atPath: $0.disk.path) }
        guard !back.isEmpty else { return }
        missingDisk.removeAll { m in back.contains { $0.id == m.id } }
        all.append(contentsOf: back)
    }

    /// Removes a cut job with no real disk, lists a finished one, keeps the rest; nothing while the list is unread.
    private func removeLeftovers() {
        guard store.trusted else {
            TuxLog.log("machines", "the list of machines could not be read: no machine folder is removed")
            return
        }
        cleanedUp = true
        FirstBootSecret.sweep(machines: knownIDs.union(unreadableRecords.compactMap(\.id)))
        let result = scan()
        if !result.recovered.isEmpty {
            list(result.recovered)
            for machine in result.recovered { TuxLog.log("machines", "\(machine.name) finished installing but was not listed: listed again") }
            persist()
        }
        for item in result.removable {
            TuxLog.log("machines", "removing the unfinished machine \(item.lastPathComponent)")
            try? PathGuard.remove(item, inside: Self.root)
        }
        for item in result.kept { TuxLog.log("machines", "the folder \(item.lastPathComponent) is not in the list and Tuxedo did not start it: kept") }
        if !result.keptWithDisk.isEmpty { notices.postOnce(MachineNotice(kind: .folderKept, count: result.keptWithDisk.count)) }
    }

    private var knownIDs: Set<UUID> { Set((all + installing + missingDisk).map(\.id)) }

    private func scan() -> MachineListStore.Rescan {
        MachineListStore.rescan(root: Self.root, known: knownIDs, skip: Set(jobs.keys), badRecordIDs: Set(unreadableRecords.compactMap(\.id)),
                                defaultRAMMB: Device.suggestedRAMGB * 1024)
    }

    /// By id: a machine is listed once.
    private func list(_ machines: [VirtualMachine]) {
        let ids = Set(machines.map(\.id))
        unreadableRecords.removeAll { $0.id.map(ids.contains) ?? false }
        for m in machines where !knownIDs.contains(m.id) { all.append(m) }
    }

    /// "Look for Machines": lists machine folders the list lost. It removes nothing. Returns how many it listed.
    @discardableResult
    func rescan() -> Int {
        recheckDisks()
        let result = scan()
        let before = knownIDs.count
        list(result.recovered)
        let found = knownIDs.count - before
        if found > 0 {
            store.acceptRescan() // the folders are the truth now; the damaged file is copied aside at the save
            if persist() {
                notices.first(.listUnreadable).map { notices.remove($0.id) }
                listSource = .list
                notices.post(MachineNotice(kind: .machinesFound, count: found))
            }
        }
        TuxLog.log("machines", "rescan listed \(found) machines")
        return found
    }

    nonisolated static var root: URL { MachinePaths.root }
    nonisolated static func directory(for id: UUID) -> URL { MachinePaths.directory(for: id) }
    /// Where Finder file sharing puts what the user drops on Tuxedo.
    nonisolated static var inbox: URL { FileManager.default.urls(for: .documentDirectory, in: .userDomainMask)[0] }

    // MARK: Import

    /// Folders dropped into Tuxedo's Documents over Finder (or the Files app) that look like
    /// an exported machine are moved in. A move, not a copy: a disk image is tens of gigabytes.
    func collectImports() {
        Task { await collect() }
    }

    private func collect() async {
        guard importing == nil, let items = try? FileManager.default.contentsOfDirectory(at: Self.inbox, includingPropertiesForKeys: nil) else { return }
        for folder in items {
            guard Self.hasDisk(folder), MachineFolder.read(folder) != .failure(.unreadable),
                  MachineFolder.required.allSatisfy({ FileManager.default.fileExists(atPath: folder.appendingPathComponent($0).path) }) else { continue }
            if case .failure(.newerFormat) = MachineFolder.read(folder), !reportedFolders.insert(folder.path).inserted { continue } // told once per launch
            await adopt(folder, move: true)
        }
    }

    /// A folder chosen in the Files picker: copied (it may be on another volume).
    func importFolder(_ folder: URL) {
        Task {
            let scoped = folder.startAccessingSecurityScopedResource()
            defer { if scoped { folder.stopAccessingSecurityScopedResource() } }
            await adopt(folder, move: false)
        }
    }

    private func adopt(_ folder: URL, move: Bool) async {
        var noticeID: UUID?
        do {
            let info: MachineFile
            switch MachineFolder.read(folder) {
            case .success(let file): info = file
            case .failure(.newerFormat): throw message("Update Tuxedo in the App Store to use this machine.")
            case .failure(.unreadable): throw message("The folder has no readable machine.json.")
            }
            let missing = MachineFolder.required.filter { !FileManager.default.fileExists(atPath: folder.appendingPathComponent($0).path) }
            guard missing.isEmpty, Self.hasDisk(folder) else { throw message("The folder is missing \((missing + (Self.hasDisk(folder) ? [] : ["disk.img"])).joined(separator: ", ")).") }
            var machine = info.machine(diskBytes: 0, fallbackName: folder.lastPathComponent, fallbackRAMMB: 2048)
            importing = machine.name
            noticeID = notices.post(MachineNotice(kind: .adding, machine: machine.name, progress: 0))
            unpacked = 0
            let dest = machine.directory
            let fm = FileManager.default
            try fm.createDirectory(at: dest, withIntermediateDirectories: true)
            let installing = dest.appendingPathComponent(MachinePaths.installingMarker)
            try Data("import".utf8).write(to: installing)
            excludeFromBackup()
            for name in MachineFolder.files {
                let from = folder.appendingPathComponent(name)
                guard fm.fileExists(atPath: from.path) else { continue }
                if move { try fm.moveItem(at: from, to: dest.appendingPathComponent(name)) }
                else { try fm.copyItem(at: from, to: dest.appendingPathComponent(name)) }
            }
            let packed = folder.appendingPathComponent(Self.packedDisk)
            if fm.fileExists(atPath: packed.path) {
                // Off the main thread: unpacking tens of gigabytes takes minutes.
                let target = machine.disk.path, source = packed.path
                let ok = await Task.detached { () -> Bool in
                    hv_sparse_unpack(source, target, { done, total, _ in
                        let fraction = Double(done) / Double(max(total, 1))
                        Task { @MainActor in Machines.shared.unpacked = fraction; Machines.shared.noticeProgress(.adding, fraction) }
                    }, nil) == 0
                }.value
                guard ok else { try? PathGuard.remove(dest, inside: Self.root); throw message("The packed disk could not be unpacked (not enough space?).") }
                if move { try? fm.removeItem(at: packed) }
            }
            if move { try? fm.removeItem(at: folder) }
            machine.diskBytes = (try? fm.attributesOfItem(atPath: machine.disk.path)[.size] as? Int64) ?? 0
            try? MachineFolder.writeIdentity(of: machine, in: dest) // the folder names itself: a rescan finds it
            list([machine])
            guard persist() else { throw message("The list of machines could not be saved. The files are in Tuxedo's folder; Look for Machines finds them.") }
            try? fm.removeItem(at: installing) // after the list has it
            if let noticeID { notices.remove(noticeID) }
            TuxLog.log("machines", "imported \(machine.name) (\(machine.diskBytes >> 30) GB disk)")
        } catch {
            lastError = error.localizedDescription
            let name = importing ?? folder.lastPathComponent
            notices.post(MachineNotice(kind: .addFailed, machine: name, detail: error.localizedDescription), replacing: noticeID)
            TuxLog.log("machines", "import of \(folder.lastPathComponent) failed: \(error.localizedDescription)")
        }
        importing = nil
    }

    fileprivate func noticeProgress(_ kind: MachineNotice.Kind, _ fraction: Double) {
        guard let n = notices.first(kind) else { return }
        notices.progress(n.id, fraction)
    }

    // MARK: Guard

    /// The session phase of this machine; `.off` when the session holds another machine or none.
    private func sessionPhase(of id: UUID) -> SessionPhase {
        ConfigPolicy.phase(of: id, in: SessionOwner.shared.core)
    }

    /// Why Remove, Export or Duplicate must not touch this machine now; nil when it may.
    func refusal(for machine: VirtualMachine, _ operation: MachineGuard.Operation) -> MachineGuard.Refusal? {
        MachineGuard.refusal(for: machine, session: sessionPhase(of: machine.id), jobRunning: jobs[machine.id] != nil, operation: operation)
    }

    /// May this machine start now? The session's start path asks.
    func startRefusal(_ id: UUID) -> MachineGuard.Refusal? {
        guard let machine = (all + installing + missingDisk).first(where: { $0.id == id }) else { return nil }
        let refusal = MachineGuard.mayStart(machine, job: jobs[id])
        lastStartRefusal = refusal.map { StartRefusal(machine: id, refusal: $0) }
        return refusal
    }

    private var freeBytes: Int64 {
        (try? Self.root.resourceValues(forKeys: [.volumeAvailableCapacityForImportantUsageKey]))?.volumeAvailableCapacityForImportantUsage ?? 0
    }

    // MARK: Export

    /// Exports to Documents/Exports, which the Files app reaches.
    func export(_ machine: VirtualMachine) {
        guard exporting == nil, importing == nil, !packing else { return } // a cancelled export may still be packing its partial folder
        if let refusal = refusal(for: machine, .export) {
            lastError = refusal.message
            notices.post(MachineNotice(kind: .exportFailed, machine: machine.name, detail: refusal.message))
            return
        }
        exporting = machine.name
        exportID = machine.id
        exported = 0
        lastExport = nil
        lastError = nil
        let token = board.begin([machine.id], .exporting)
        exportToken = token
        let noticeID = notices.post(MachineNotice(kind: .exporting, machine: machine.name, progress: 0))
        KeepAwake.set(.export, true) // a locked screen would suspend the app mid-way
        Task {
            defer {
                if board.end(token) { // not cancelled: the cancel already cleared all this
                    exporting = nil
                    exportToken = nil
                    KeepAwake.set(.export, false)
                }
            }
            do {
                let folder = try await writeExport(machine, token: token)
                guard board.isLive(token) else { return }
                lastExport = folder
                notices.post(MachineNotice(kind: .exportFinished, machine: machine.name), replacing: noticeID)
            } catch {
                guard board.isLive(token) else { return }
                lastError = error.localizedDescription
                notices.post(MachineNotice(kind: .exportFailed, machine: machine.name, detail: error.localizedDescription), replacing: noticeID)
                TuxLog.log("machines", "export of \(machine.name) failed: \(error.localizedDescription)")
            }
        }
    }

    /// Lets go of the export now: the machine may start and another export may begin. The packer cannot be stopped, so its
    /// result is dropped and its partial folder is removed when it ends.
    func cancelExport() {
        guard let token = exportToken, board.end(token) else { return }
        exportToken = nil
        exporting = nil
        KeepAwake.set(.export, false)
        notices.first(.exporting).map { notices.post(MachineNotice(kind: .exportStopped, machine: $0.machine), replacing: $0.id) }
    }

    private func writeExport(_ machine: VirtualMachine, token: UUID) async throws -> URL {
        let fm = FileManager.default
        let exports = Self.inbox.appendingPathComponent(StorageLayout.exportsFolder, isDirectory: true)
        let (final, partial) = ExportFolder.paths(for: machine.name, in: exports)
        try fm.createDirectory(at: exports, withIntermediateDirectories: true)
        try PathGuard.remove(partial, inside: exports) // a cut-short export of this name; the earlier whole one stays until the new one is whole
        let used = (try? machine.disk.resourceValues(forKeys: [.totalFileAllocatedSizeKey]))?.totalFileAllocatedSize ?? 0
        let free = freeBytes
        let needed = Int64(used) + (256 << 20)
        if free > 0 && free < needed {
            throw message("Exporting \(machine.name) needs about \(ByteText.string(UInt64(needed))) free; this \(Device.name) has \(ByteText.string(UInt64(free))). Deleting a downloaded Linux image (Install, the trash button) frees space.")
        }
        try fm.createDirectory(at: partial, withIntermediateDirectories: true)
        Self.excludeFromBackup(exports) // an export folder in Tuxedo's own Documents stays out of backups
        Self.excludeFromBackup(partial)
        do {
            try fm.copyItem(at: machine.firmware, to: partial.appendingPathComponent("u-boot.bin"))
            try JSONSerialization.data(withJSONObject: MachineFolder.exportInfo(machine)).write(to: partial.appendingPathComponent("machine.json"))
            let source = machine.disk.path, target = partial.appendingPathComponent(Self.packedDisk).path
            packing = true
            defer { packing = false }
            let ok = await Task.detached { () -> Bool in
                hv_sparse_pack_progress(source, target, { done, total, _ in
                    let fraction = Double(done) / Double(max(total, 1))
                    Task { @MainActor in Machines.shared.exported = fraction; Machines.shared.noticeProgress(.exporting, fraction) }
                }, nil) == 0
            }.value
            guard ok else { throw message("The disk could not be written (not enough space?).") }
            guard board.isLive(token) else { throw message("The export was stopped.") } // cancelled while packing: nothing is published
            try ExportFolder.publish(partial: partial, final: final, inside: exports)
        } catch {
            try? PathGuard.remove(partial, inside: exports)
            throw error
        }
        TuxLog.log("machines", "exported \(machine.name) to \(final.path)")
        return final
    }

    // MARK: Duplicate

    /// A copy under a new id and name, off the main thread; throws MachineGuard.Refusal or MachineDuplicate.Failure.
    @discardableResult
    func duplicate(_ id: UUID, name: String) async throws -> VirtualMachine {
        guard let source = all.first(where: { $0.id == id }) else { throw MachineDuplicate.Failure.noDisk }
        if let refusal = refusal(for: source, .duplicate) { throw refusal }
        let newID = UUID()
        let token = board.begin([id, newID], .duplicating) // a rescan must not list the new folder while the copy fills it
        duplicateCancel.reset()
        let noticeID = notices.post(MachineNotice(kind: .duplicating, machine: source.name))
        defer { board.end(token) }
        let root = Self.root, free = freeBytes, flag = duplicateCancel
        do {
            let copy = try await Task.detached {
                try MachineDuplicate.run(source: source, from: source.directory, newName: name, root: root, free: free, newID: newID, cancelled: { flag.isSet })
            }.value
            excludeFromBackup()
            list([copy])
            guard persist() else {
                all.removeAll { $0.id == copy.id }
                try? PathGuard.remove(copy.directory, inside: root) // ours: made a moment ago
                throw MachineDuplicate.Failure.copyFailed("The list of machines could not be saved.")
            }
            notices.remove(noticeID)
            TuxLog.log("machines", "duplicated \(source.name) as \(copy.name)")
            return copy
        } catch {
            var notice = MachineNotice(kind: .duplicateFailed, machine: source.name, detail: error.localizedDescription)
            if case MachineDuplicate.Failure.lowSpace(let free) = error { notice.bytes = free }
            if case MachineDuplicate.Failure.cancelled = error { notices.remove(noticeID) }
            else { notices.post(notice, replacing: noticeID) }
            throw error
        }
    }

    func cancelDuplicate() { duplicateCancel.set() }

    // MARK: Changing records

    /// A machine made here (the installer), already in its directory.
    func add(_ machine: VirtualMachine) {
        all.removeAll { $0.id == machine.id }
        all.append(machine)
        persist()
        if FileManager.default.fileExists(atPath: machine.directory.path) { try? MachineFolder.writeIdentity(of: machine, in: machine.directory) }
    }

    private func existing(_ id: UUID) -> VirtualMachine? { (all + missingDisk + installing).first { $0.id == id } }
    /// The saved machine, whole or on its way.
    func find(_ id: UUID) -> VirtualMachine? { existing(id) }

    /// Changes a whole machine's record, or one whose disk is missing. False when there is none.
    @discardableResult
    private func modify(_ id: UUID, _ change: (inout VirtualMachine) -> Void) -> Bool {
        if let i = all.firstIndex(where: { $0.id == id }) { change(&all[i]); return true }
        if let i = missingDisk.firstIndex(where: { $0.id == id }) { change(&missingDisk[i]); return true }
        if let i = installing.firstIndex(where: { $0.id == id }) { change(&installing[i]); return true }
        return false
    }

    /// Settings only: folders, forwards, user, report and issue change through their own calls. An invalid name keeps the old one.
    func update(_ machine: VirtualMachine) {
        guard let old = existing(machine.id) else { return }
        var machine = machine
        machine.folders = old.folders
        machine.forwards = old.forwards
        machine.guestUser = old.guestUser
        machine.additionsReport = old.additionsReport
        machine.additionsPromptDismissed = old.additionsPromptDismissed
        machine.install = old.install
        machine.issue = old.issue
        machine.lastRun = old.lastRun
        machine.firstStart = old.firstStart
        if MachineName.problem(machine.name) != nil { machine.name = old.name }
        modify(machine.id) { $0 = machine }
        persist()
        writeIdentity(machine)
    }

    /// machine.json follows the record, so a rescan brings the settings back too.
    private func writeIdentity(_ machine: VirtualMachine) {
        guard machine.install == nil, FileManager.default.fileExists(atPath: machine.directory.path) else { return } // it also marks the folder as installed
        try? MachineFolder.writeIdentity(of: machine, in: machine.directory)
    }

    func updateFolders(of id: UUID, _ change: (inout [SharedFolder]) -> Void) {
        guard modify(id, { m in
            var list = m.folders ?? []
            change(&list)
            m.folders = list.isEmpty ? nil : list
        }), let m = existing(id) else { return }
        persist()
        writeIdentity(m)
    }

    func updateForwards(of id: UUID, _ change: (inout [PortForward]) -> Void) {
        guard modify(id, { m in
            var list = m.forwards ?? []
            change(&list)
            m.forwards = list.isEmpty ? nil : list
        }), let m = existing(id) else { return }
        persist()
        writeIdentity(m)
    }

    /// The Additions report, the dismissed prompt and the guest's user name: the session's Additions model writes them.
    func updateAdditions(of id: UUID, _ change: (inout VirtualMachine) -> Void) {
        guard let before = existing(id) else { return }
        var machine = before
        change(&machine)
        guard machine != before else { return }
        modify(id) { $0 = machine }
        persist()
    }

    /// The first-start ledger: only the first-start writer calls this. `update` keeps the plan as it is.
    func updateFirstStart(of id: UUID, _ plan: FirstStartPlan?) {
        guard let before = existing(id), before.firstStart != plan else { return }
        modify(id) { $0.firstStart = plan }
        persist()
    }

    /// The machine's saved problem. It replaces an older one and shows until it is fixed or dismissed.
    func setIssue(_ reason: MachineIssue.Reason, detail: String? = nil, of id: UUID) {
        guard let m = existing(id), m.issue?.reason != reason || m.issue?.dismissed == true || m.issue?.detail != detail else { return }
        modify(id) { $0.issue = MachineIssue(reason, detail: detail) }
        persist()
    }

    func setLastRun(_ run: LastRun, of id: UUID) {
        modify(id) { $0.lastRun = run }
        persist()
    }

    func dismissIssue(of id: UUID) {
        guard var issue = existing(id)?.issue, issue.dismissable, !issue.dismissed else { return }
        issue.dismissed = true
        modify(id) { $0.issue = issue }
        persist()
    }

    func clearIssue(of id: UUID, reason: MachineIssue.Reason? = nil) {
        guard let issue = existing(id)?.issue, reason == nil || issue.reason == reason else { return }
        modify(id) { $0.issue = nil }
        persist()
    }

    func dismissNotice(_ id: UUID) { notices.dismiss(id) }

    // MARK: Removing

    /// The installer's cancel: folder, wallet and record go, disk included. Remove uses `remove(_:mode:)`.
    func delete(_ id: UUID) {
        try? MachineRemoval.deleteFiles(directory: Self.directory(for: id), inside: Self.root)
        KeychainStore.removeAll(machine: id)
        dropRecord(id)
        persist()
    }

    private func dropRecord(_ id: UUID) {
        store.willRemove([id])
        all.removeAll { $0.id == id }
        installing.removeAll { $0.id == id }
        missingDisk.removeAll { $0.id == id }
    }

    /// Saves the list without the machine first, then moves or deletes the files; a failure puts the record back.
    @discardableResult
    func remove(_ id: UUID, mode: RemoveMode) throws -> URL? {
        guard let machine = (all + installing + missingDisk).first(where: { $0.id == id }) else { return nil }
        if let refusal = refusal(for: machine, .remove) { throw refusal }
        let wasAll = all.contains { $0.id == id }, wasInstalling = installing.contains { $0.id == id }
        dropRecord(id)
        guard persist() else {
            store.cancelRemoval([id])
            restore(machine, whole: wasAll, installing: wasInstalling)
            throw MachineRemoval.Failure.moveFailed("The list of machines could not be saved.")
        }
        var kept: URL?
        do {
            switch mode {
            case .keepFiles: kept = try MachineRemoval.keepFiles(machine: machine, from: machine.directory, removedRoot: MachineRemoval.removedRoot())
            case .deleteFiles: try MachineRemoval.deleteFiles(directory: machine.directory, inside: Self.root)
            }
        } catch {
            store.cancelRemoval([id])
            restore(machine, whole: wasAll, installing: wasInstalling)
            persist()
            throw error
        }
        KeychainStore.removeAll(machine: id)
        TuxLog.log("machines", "removed \(machine.name) (\(mode == .keepFiles ? "files kept" : "files deleted"))")
        return kept
    }

    private func restore(_ machine: VirtualMachine, whole: Bool, installing wasInstalling: Bool) {
        if wasInstalling { installing.append(machine) } else if whole { all.append(machine) } else { missingDisk.append(machine) }
    }

    // MARK: Install

    func addInstalling(_ machine: VirtualMachine) {
        installing.removeAll { $0.id == machine.id }
        installing.append(machine)
        persist()
    }

    func setInstall(_ id: UUID, _ state: InstallState) {
        guard let i = installing.firstIndex(where: { $0.id == id }), installing[i].install != state else { return }
        installing[i].install = state
        persist()
    }

    func finishInstall(_ id: UUID) {
        guard let i = installing.firstIndex(where: { $0.id == id }) else { return }
        var machine = installing.remove(at: i)
        machine.install = nil
        machine.diskBytes = machine.logicalDiskBytes
        all.removeAll { $0.id == id }
        all.append(machine)
        persist()
        writeIdentity(machine)
    }

    /// The row's one state (ListRow): the session, the install queue, the files, a job, the saved issue.
    func rowState(for machine: VirtualMachine, startQueued: Bool = false) -> ListRowState {
        let owner = SessionOwner.shared
        return ListRow.state(machine: machine, core: owner.core, gateCovered: owner.gate.covered, now: ProcessInfo.processInfo.systemUptime,
                             install: LinuxInstaller.shared.queue.row(machine.id),
                             files: RowFiles(diskPresent: machine.install != nil || FileManager.default.fileExists(atPath: machine.disk.path)),
                             startQueued: startQueued, job: jobs[machine.id])
    }

    // MARK: Saving

    /// Disk images are tens of gigabytes: keep them out of iCloud and computer backups.
    private func excludeFromBackup() { Self.excludeFromBackup(Self.root) }

    nonisolated static func excludeFromBackup(_ dir: URL) { BackupFlag.exclude(dir) }

    /// A refused or failed save shows one notice; memory keeps the change for the next good save.
    @discardableResult
    private func persist() -> Bool {
        var outcome = store.save(all + installing + missingDisk, keeping: unreadableRecords)
        if case .refusedLoss = outcome, let merged = store.reconcile(all + installing + missingDisk, keeping: unreadableRecords) {
            // the file changed under us: what is only on disk joins memory, then the save goes again
            let known = Set((all + installing + missingDisk).map(\.id))
            let parts = MachineList.partition(merged.machines.filter { !known.contains($0.id) })
            all += parts.whole
            installing += parts.installing
            missingDisk += parts.missingDisk
            unreadableRecords = merged.unreadable
            TuxLog.log("machines", "machines.json changed outside the app: its other records were kept")
            outcome = store.save(all + installing + missingDisk, keeping: unreadableRecords)
        }
        excludeFromBackup()
        if outcome.ok {
            notices.first(.saveFailed).map { notices.remove($0.id) }
            if store.backupFailed {
                TuxLog.log("machines", "machines.json.bak could not be written")
                notices.postOnce(MachineNotice(kind: .saveFailed, problem: .backupFailed))
            }
            return true
        }
        TuxLog.log("machines", "the list was not saved: \(outcome)")
        notices.postOnce(MachineNotice(kind: .saveFailed, problem: outcome.problem))
        return false
    }

    private func message(_ text: String) -> NSError {
        NSError(domain: "Tux", code: 1, userInfo: [NSLocalizedDescriptionKey: text])
    }
}

extension Device {
    /// Pixels per point of the panel: the scale the display layer draws at.
    static var nativeScale: CGFloat { UIScreen.main.nativeScale }
}
