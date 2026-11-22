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
    /// A machine whose record is listed and whose disk file is gone. The record stays, so settings and folders survive a
    /// disk that comes back; the present screens do not list it.
    @Published private(set) var missingDisk: [VirtualMachine] = []
    @Published private(set) var importing: String?
    /// The last error for the present screens. The new screens use `notices` and each machine's `issue`.
    @Published var lastError: String?
    @Published private(set) var notices = NoticeList()
    /// Records of machines.json that did not decode: kept as they were in every save.
    @Published private(set) var unreadableRecords: [RawRecord] = []
    @Published private(set) var listSource = MachineListStore.Source.none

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
    @Published private(set) var exported: Double = 0
    /// The last finished export, ready to be moved out of Tuxedo.
    @Published var lastExport: URL?

    /// Machines with an export or a duplicate running: Remove, Export and Duplicate refuse them.
    private var busy: Set<UUID> = []
    private let duplicateCancel = CancelFlag()

    private let store = MachineListStore(root: MachinePaths.root)

    private init() {
        load()
        removeLeftovers()
    }

    /// Machine folders nothing refers to (an install cut short by a crash or by quitting): their disks take real space.
    /// A folder whose install finished (Tuxedo stopped before it was listed) is listed again instead, and nothing is
    /// removed when the list itself could not be read: every machine would look unreferenced.
    /// A folder that Tuxedo did not start (MachineList.leftover) is kept: it can be a copy put there from outside.
    private func removeLeftovers() {
        if listSource == .unreadable {
            TuxLog.log("machines", "the list of machines could not be read: no machine folder is removed")
            return
        }
        let result = MachineListStore.rescan(root: Self.root, known: knownIDs, badRecordIDs: Set(unreadableRecords.compactMap(\.id)),
                                             defaultRAMMB: Device.suggestedRAMGB * 1024)
        if !result.recovered.isEmpty {
            list(result.recovered)
            for machine in result.recovered { TuxLog.log("machines", "\(machine.name) finished installing but was not listed: listed again") }
            save()
        }
        for item in result.removable {
            TuxLog.log("machines", "removing the unfinished machine \(item.lastPathComponent)")
            try? FileManager.default.removeItem(at: item)
        }
        for item in result.kept { TuxLog.log("machines", "the folder \(item.lastPathComponent) is not in the list and Tuxedo did not start it: kept") }
    }

    private var knownIDs: Set<UUID> { Set((all + installing + missingDisk).map(\.id)) }

    /// Puts recovered machines in the list; a bad record of the same id is replaced by the folder's own file.
    private func list(_ machines: [VirtualMachine]) {
        let ids = Set(machines.map(\.id))
        unreadableRecords.removeAll { $0.id.map(ids.contains) ?? false }
        all.append(contentsOf: machines)
    }

    /// "Look for Machines": lists machine folders the list lost, and machines whose disk came back.
    /// It removes nothing. Returns how many it listed.
    @discardableResult
    func rescan() -> Int {
        let back = missingDisk.filter { FileManager.default.fileExists(atPath: $0.disk.path) }
        missingDisk.removeAll { m in back.contains { $0.id == m.id } }
        all.append(contentsOf: back)
        let result = MachineListStore.rescan(root: Self.root, known: knownIDs, badRecordIDs: Set(unreadableRecords.compactMap(\.id)),
                                             defaultRAMMB: Device.suggestedRAMGB * 1024)
        list(result.recovered)
        let found = back.count + result.recovered.count
        if found > 0, save() {
            if listSource == .unreadable { listSource = .list }
            for n in notices.items where n.kind == .listUnreadable { notices.dismiss(n.id) }
            notices.post(MachineNotice(kind: .machinesFound, count: found))
        }
        TuxLog.log("machines", "rescan listed \(found) machines")
        return found
    }

    nonisolated static var root: URL { MachinePaths.root }
    nonisolated static func directory(for id: UUID) -> URL { MachinePaths.directory(for: id) }
    /// Where Finder file sharing puts what the user drops on Tuxedo.
    nonisolated static var inbox: URL { FileManager.default.urls(for: .documentDirectory, in: .userDomainMask)[0] }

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
            case .failure(.newerFormat): throw message("This machine needs a newer Tuxedo. Update Tuxedo in the App Store.")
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
            try Data().write(to: installing)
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
                guard ok else { try? fm.removeItem(at: dest); throw message("The packed disk could not be unpacked (not enough space?).") }
                if move { try? fm.removeItem(at: packed) }
            }
            if move { try? fm.removeItem(at: folder) }
            machine.diskBytes = (try? fm.attributesOfItem(atPath: machine.disk.path)[.size] as? Int64) ?? 0
            try? MachineFolder.writeIdentity(of: machine, in: dest) // the folder names itself: a rescan finds it
            all.append(machine)
            save()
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

    /// The session phase of this machine; `.off` when the session holds another machine or none.
    private func sessionPhase(of id: UUID) -> SessionPhase {
        ConfigPolicy.phase(of: id, in: SessionOwner.shared.core)
    }

    /// Why Remove, Export or Duplicate must not touch this machine now; nil when it may.
    func refusal(for machine: VirtualMachine, _ operation: MachineGuard.Operation) -> MachineGuard.Refusal? {
        MachineGuard.refusal(for: machine, session: sessionPhase(of: machine.id), jobRunning: busy.contains(machine.id), operation: operation)
    }

    private var freeBytes: Int64 {
        (try? Self.root.resourceValues(forKeys: [.volumeAvailableCapacityForImportantUsageKey]))?.volumeAvailableCapacityForImportantUsage ?? 0
    }

    /// Makes a folder "Bring in a machine" can read back,
    /// in Documents/Exports, which the Files app can reach. Deleting Tuxedo deletes that folder too,
    /// so it has to be moved out of Tuxedo before a reinstall that replaces the app's data.
    func export(_ machine: VirtualMachine) {
        guard exporting == nil, importing == nil else { return }
        if let refusal = refusal(for: machine, .export) {
            lastError = refusal.message
            notices.post(MachineNotice(kind: .exportFailed, machine: machine.name, detail: refusal.message))
            return
        }
        exporting = machine.name
        exported = 0
        lastExport = nil
        lastError = nil
        busy.insert(machine.id)
        let noticeID = notices.post(MachineNotice(kind: .exporting, machine: machine.name, progress: 0))
        UIApplication.shared.isIdleTimerDisabled = true // a locked screen would suspend the app mid-way
        Task {
            defer {
                exporting = nil
                busy.remove(machine.id)
                UIApplication.shared.isIdleTimerDisabled = false
            }
            do {
                lastExport = try await writeExport(machine)
                notices.post(MachineNotice(kind: .exportFinished, machine: machine.name), replacing: noticeID)
            } catch {
                lastError = error.localizedDescription
                notices.post(MachineNotice(kind: .exportFailed, machine: machine.name, detail: error.localizedDescription), replacing: noticeID)
                TuxLog.log("machines", "export of \(machine.name) failed: \(error.localizedDescription)")
            }
        }
    }

    private func writeExport(_ machine: VirtualMachine) async throws -> URL {
        let fm = FileManager.default
        let exports = Self.inbox.appendingPathComponent("Exports", isDirectory: true)
        let safeName = machine.name.replacingOccurrences(of: "/", with: "-")
        let final = exports.appendingPathComponent(safeName, isDirectory: true)
        // Not under its final name until it is whole, so a cut-short export can't be mistaken for a machine.
        let partial = exports.appendingPathComponent(safeName + ".partial", isDirectory: true)
        try? fm.removeItem(at: partial)
        try? fm.removeItem(at: final)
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
            let ok = await Task.detached { () -> Bool in
                hv_sparse_pack_progress(source, target, { done, total, _ in
                    let fraction = Double(done) / Double(max(total, 1))
                    Task { @MainActor in Machines.shared.exported = fraction; Machines.shared.noticeProgress(.exporting, fraction) }
                }, nil) == 0
            }.value
            guard ok else { throw message("The disk could not be written (not enough space?).") }
            try fm.moveItem(at: partial, to: final)
        } catch {
            try? fm.removeItem(at: partial)
            throw error
        }
        TuxLog.log("machines", "exported \(machine.name) to \(final.path)")
        return final
    }

    /// A copy of a machine under a new id and name (MachineDuplicate). The files are cloned on APFS; the copy is off the
    /// main thread. A copy that fails or is cancelled leaves nothing. Throws MachineGuard.Refusal or MachineDuplicate.Failure.
    @discardableResult
    func duplicate(_ id: UUID, name: String) async throws -> VirtualMachine {
        guard let source = all.first(where: { $0.id == id }) else { throw MachineDuplicate.Failure.noDisk }
        if let refusal = refusal(for: source, .duplicate) { throw refusal }
        busy.insert(id)
        duplicateCancel.reset()
        let noticeID = notices.post(MachineNotice(kind: .duplicating, machine: source.name))
        defer { busy.remove(id) }
        let root = Self.root, free = freeBytes, flag = duplicateCancel
        do {
            let copy = try await Task.detached {
                try MachineDuplicate.run(source: source, from: source.directory, newName: name, root: root, free: free, cancelled: { flag.isSet })
            }.value
            excludeFromBackup()
            all.append(copy)
            save()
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

    /// A machine made here (the installer), already in its directory.
    func add(_ machine: VirtualMachine) {
        all.removeAll { $0.id == machine.id }
        all.append(machine)
        save()
        if FileManager.default.fileExists(atPath: machine.directory.path) { try? MachineFolder.writeIdentity(of: machine, in: machine.directory) }
    }

    /// Every field but the folders, forwards, guest user, issue and Additions fields: settings and the session change those
    /// with updateFolders, updateForwards, updateAdditions and the issue calls, so an older copy of the record cannot put
    /// back a stale bookmark, forward, user name, report or issue.
    func update(_ machine: VirtualMachine) {
        guard let i = all.firstIndex(where: { $0.id == machine.id }) else { return }
        var machine = machine
        machine.folders = all[i].folders
        machine.forwards = all[i].forwards
        machine.guestUser = all[i].guestUser
        machine.additionsReport = all[i].additionsReport
        machine.additionsPromptDismissed = all[i].additionsPromptDismissed
        machine.install = all[i].install
        machine.issue = all[i].issue
        all[i] = machine
        save()
        writeIdentity(machine)
    }

    /// machine.json follows the record, so a rescan brings the settings back too.
    private func writeIdentity(_ machine: VirtualMachine) {
        guard FileManager.default.fileExists(atPath: machine.directory.path) else { return }
        try? MachineFolder.writeIdentity(of: machine, in: machine.directory)
    }

    func updateFolders(of id: UUID, _ change: (inout [SharedFolder]) -> Void) {
        guard let i = all.firstIndex(where: { $0.id == id }) else { return }
        var list = all[i].folders ?? []
        change(&list)
        all[i].folders = list.isEmpty ? nil : list
        save()
        writeIdentity(all[i])
    }

    func updateForwards(of id: UUID, _ change: (inout [PortForward]) -> Void) {
        guard let i = all.firstIndex(where: { $0.id == id }) else { return }
        var list = all[i].forwards ?? []
        change(&list)
        all[i].forwards = list.isEmpty ? nil : list
        save()
        writeIdentity(all[i])
    }

    /// The Additions report, the dismissed prompt and the guest's user name: the session's Additions model writes them.
    func updateAdditions(of id: UUID, _ change: (inout VirtualMachine) -> Void) {
        guard let i = all.firstIndex(where: { $0.id == id }) else { return }
        let before = all[i]
        var machine = before
        change(&machine)
        guard machine != before else { return }
        all[i] = machine
        save()
    }

    /// The machine's saved problem. It replaces an older one and shows until it is fixed or dismissed.
    func setIssue(_ reason: MachineIssue.Reason, detail: String? = nil, of id: UUID) {
        guard let i = all.firstIndex(where: { $0.id == id }) else { return }
        let issue = MachineIssue(reason, detail: detail)
        guard all[i].issue?.reason != reason || all[i].issue?.dismissed == true || all[i].issue?.detail != detail else { return }
        all[i].issue = issue
        save()
    }

    func dismissIssue(of id: UUID) {
        guard let i = all.firstIndex(where: { $0.id == id }), var issue = all[i].issue, issue.dismissable, !issue.dismissed else { return }
        issue.dismissed = true
        all[i].issue = issue
        save()
    }

    func clearIssue(of id: UUID, reason: MachineIssue.Reason? = nil) {
        guard let i = all.firstIndex(where: { $0.id == id }), let issue = all[i].issue, reason == nil || issue.reason == reason else { return }
        all[i].issue = nil
        save()
    }

    func dismissNotice(_ id: UUID) { notices.dismiss(id) }

    /// The installer's cancel and its cleanup: the folder, the wallet and the record go, disk included. A person's cancel
    /// of an install is the choice; Remove uses `remove(_:mode:)`.
    func delete(_ id: UUID) {
        MachineRemoval.deleteFiles(directory: Self.directory(for: id))
        KeychainStore.removeAll(machine: id)
        forget(id)
    }

    private func forget(_ id: UUID) {
        all.removeAll { $0.id == id }
        installing.removeAll { $0.id == id }
        missingDisk.removeAll { $0.id == id }
        save()
    }

    /// Remove a machine. Keep Files moves disk.img, u-boot.bin and machine.json to Documents/Removed Machines/<name> and
    /// returns that folder; Delete Files erases the folder. Either way the wallet items go. Nothing is touched when the
    /// machine is refused or a move fails. Throws MachineGuard.Refusal or MachineRemoval.Failure.
    @discardableResult
    func remove(_ id: UUID, mode: RemoveMode) throws -> URL? {
        guard let machine = (all + installing + missingDisk).first(where: { $0.id == id }) else { return nil }
        if let refusal = refusal(for: machine, .remove) { throw refusal }
        var kept: URL?
        switch mode {
        case .keepFiles:
            kept = try MachineRemoval.keepFiles(machine: machine, from: machine.directory, removedRoot: MachineRemoval.removedRoot())
        case .deleteFiles:
            MachineRemoval.deleteFiles(directory: machine.directory)
        }
        KeychainStore.removeAll(machine: id)
        forget(id)
        TuxLog.log("machines", "removed \(machine.name) (\(mode == .keepFiles ? "files kept" : "files deleted"))")
        return kept
    }

    func addInstalling(_ machine: VirtualMachine) {
        installing.removeAll { $0.id == machine.id }
        installing.append(machine)
        save()
    }

    func setInstall(_ id: UUID, _ state: InstallState) {
        guard let i = installing.firstIndex(where: { $0.id == id }), installing[i].install != state else { return }
        installing[i].install = state
        save()
    }

    func finishInstall(_ id: UUID) {
        guard let i = installing.firstIndex(where: { $0.id == id }) else { return }
        var machine = installing.remove(at: i)
        machine.install = nil
        machine.diskBytes = machine.logicalDiskBytes
        all.removeAll { $0.id == id }
        all.append(machine)
        save()
        writeIdentity(machine)
    }

    /// The row's one state (ListRow): the session, the install queue, the files, the saved issue.
    func rowState(for machine: VirtualMachine, startQueued: Bool = false) -> ListRowState {
        let owner = SessionOwner.shared
        return ListRow.state(machine: machine, core: owner.core, gateCovered: owner.gate.covered, now: ProcessInfo.processInfo.systemUptime,
                             install: LinuxInstaller.shared.queue.row(machine.id),
                             files: RowFiles(diskPresent: machine.install != nil || FileManager.default.fileExists(atPath: machine.disk.path)),
                             startQueued: startQueued)
    }

    /// Disk images are tens of gigabytes: keep them out of iCloud and computer backups.
    private func excludeFromBackup() { Self.excludeFromBackup(Self.root) }

    nonisolated static func excludeFromBackup(_ dir: URL) { BackupFlag.exclude(dir) }

    private func load() {
        let loaded = store.load()
        listSource = loaded.source
        unreadableRecords = loaded.read.unreadable
        let parts = MachineList.partition(loaded.read.machines)
        all = parts.whole
        installing = parts.installing
        missingDisk = parts.missingDisk
        switch loaded.source {
        case .unreadable:
            TuxLog.log("machines", "machines.json could not be read and there is no backup")
            notices.post(MachineNotice(kind: .listUnreadable))
        case .backup:
            TuxLog.log("machines", "machines.json could not be read: the backup was used")
            notices.post(MachineNotice(kind: .listRestored))
        case .list, .none: break
        }
        if !unreadableRecords.isEmpty {
            TuxLog.log("machines", "\(unreadableRecords.count) records of machines.json could not be read: kept as they are")
            notices.post(MachineNotice(kind: .recordUnreadable, count: unreadableRecords.count))
        }
    }

    /// Writes the list and its backup. Never an empty list over one that could not be read (MachineListStore).
    @discardableResult
    private func save() -> Bool {
        let ok = store.save(all + installing + missingDisk, keeping: unreadableRecords)
        excludeFromBackup()
        return ok
    }

    private func message(_ text: String) -> NSError {
        NSError(domain: "Tux", code: 1, userInfo: [NSLocalizedDescriptionKey: text])
    }
}

extension Device {
    /// Pixels per point of the panel: the scale the display layer draws at.
    static var nativeScale: CGFloat { UIScreen.main.nativeScale }
}
