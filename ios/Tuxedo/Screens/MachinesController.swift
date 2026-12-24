// SPDX-License-Identifier: GPL-2.0-or-later
import Combine
import SwiftUI

/// What the Machines screens ask the person, one at a time.
enum MachinePrompt: Identifiable, Equatable {
    case otherRunning(running: UUID, next: UUID)
    case shutDown(UUID)
    case forceStop(UUID)
    case lowSpace(free: Int64)
    case cancelInstall(UUID)
    case remove(UUID)
    case rename(UUID)
    case duplicate(UUID)
    case export(UUID)
    case details(UUID)
    case setupNotFinished(UUID)
    /// The machine asks before the person leaves it.
    case leave(UUID)

    var id: String {
        switch self {
        case .otherRunning(_, let n): return "other-\(n)"
        case .shutDown(let i): return "shut-\(i)"
        case .forceStop(let i): return "force-\(i)"
        case .lowSpace: return "low"
        case .cancelInstall(let i): return "cancel-\(i)"
        case .remove(let i): return "remove-\(i)"
        case .rename(let i): return "rename-\(i)"
        case .duplicate(let i): return "dup-\(i)"
        case .export(let i): return "export-\(i)"
        case .details(let i): return "details-\(i)"
        case .setupNotFinished(let i): return "setup-\(i)"
        case .leave(let i): return "leave-\(i)"
        }
    }

    /// The machine the prompt is about.
    var machineID: UUID? {
        switch self {
        case .shutDown(let i), .forceStop(let i), .cancelInstall(let i), .remove(let i), .rename(let i), .duplicate(let i), .export(let i), .details(let i), .setupNotFinished(let i), .leave(let i): return i
        case .otherRunning(_, let n): return n
        case .lowSpace: return nil
        }
    }

    /// Shown as a sheet, not an alert.
    var isSheet: Bool {
        switch self {
        case .duplicate, .export, .details, .remove, .setupNotFinished: return true
        default: return false
        }
    }
}

/// Thumbnails read from disk once and kept for a few seconds, so the list never reads a file while it draws.
final class ThumbnailCache {
    static let shared = ThumbnailCache()
    private final class Entry { let image: UIImage?; let at: Date; init(_ i: UIImage?, _ a: Date) { image = i; at = a } }
    private let cache = NSCache<NSString, Entry>()

    func image(at url: URL) -> UIImage? {
        let key = url.path as NSString
        if let hit = cache.object(forKey: key), Date().timeIntervalSince(hit.at) < 5 { return hit.image }
        let image = UIImage(contentsOfFile: url.path)
        cache.setObject(Entry(image, Date()), forKey: key)
        return image
    }

    func forget(_ url: URL) {
        let key = url.path as NSString
        cache.removeObject(forKey: key)
    }
}

/// What Start asks Readiness. The real one reads Readiness; a debug build can stand in for a slow or failing connect.
struct ConnectProbe {
    var isLive: () -> Bool
    var needsSetup: () -> Bool
    var begin: () -> Void
    var progressing: () -> Bool
    var cancelled: () -> Bool
    var cancel: () -> Void
    /// Where the connect is, for the start screen.
    var phase: () -> ConnectPhase = { .idle }
    /// Fresh facts before the connect. True: give the start screen's note a moment before another app opens.
    var prepare: @MainActor (UUID) async -> Bool = { _ in false }

    @MainActor static let real = ConnectProbe(
        isLive: { Readiness.shared.isLive },
        needsSetup: { Readiness.shared.silentCheck == .needsSetup },
        begin: { Readiness.shared.connect() },
        progressing: { let r = Readiness.shared; return r.starting || r.machine.connectPending || r.machine.connect.isActive },
        cancelled: { if case .cancelled = Readiness.shared.machine.connect { return true }; return false },
        cancel: { Readiness.shared.cancelConnect() },
        phase: { let r = Readiness.shared; return r.starting || r.machine.connectPending ? .checking : r.machine.connect },
        prepare: { await StartModel.shared.prepare(for: $0) })
}

/// The actions and the derived state behind the Machines screens. The session screen is still the present SessionView,
/// shown by RootView while `running` is set, under the start screen until Linux draws.
/// Row states are computed here, when an input changes, never in a view body.
@MainActor
final class MachinesController: ObservableObject {
    static let shared = MachinesController()

    @Published var running: VirtualMachine?
    @Published var prompt: MachinePrompt?
    /// The New Machine assistant.
    @Published var showInstall = false
    /// The Installing page of this machine.
    @Published var installing: UUID?
    @Published var showSettings = false
    @Published var showVault = false
    @Published var showStorage = false
    @Published var showNotices = false
    @Published var showAddExisting = false
    /// The one source of truth for the open page, on iPhone and iPad.
    @Published var selection: UUID?
    @Published private(set) var queued: UUID?
    @Published private(set) var connecting: UUID?
    @Published private(set) var rowStates: [UUID: ListRowState] = [:]
    @Published private(set) var gateOpen = false
    @Published private(set) var free: Int64 = 0
    @Published private(set) var toast: Toast?
    /// When the power key was pressed, and when the person last chose Keep Waiting.
    @Published private(set) var shutdownSince: Date?
    @Published private(set) var keptWaitingAt: Date?

    struct Toast: Equatable, Identifiable {
        var id = UUID()
        var text: String
        var showFiles: URL?
    }

    private let machines = Machines.shared
    private let owner = SessionOwner.shared
    private let starter = StartModel.shared
    var probe = ConnectProbe.real
    private var waitTask: Task<Void, Never>?
    private var overdueTask: Task<Void, Never>?
    private var toastTask: Task<Void, Never>?
    private var diskPresent: [UUID: Bool] = [:]
    private var freeAt = Date.distantPast
    private var heldUntil = Date.distantPast
    private var bag = Set<AnyCancellable>()

    private init() {
        let inputs: [AnyPublisher<Void, Never>] = [
            machines.$all.map { _ in }.eraseToAnyPublisher(),
            machines.$installing.map { _ in }.eraseToAnyPublisher(),
            machines.$missingDisk.map { _ in }.eraseToAnyPublisher(),
            machines.$jobs.map { _ in }.eraseToAnyPublisher(),
            owner.$core.map { _ in }.eraseToAnyPublisher(),
            owner.$gate.map { _ in }.eraseToAnyPublisher(),
            LinuxInstaller.shared.$queue.throttle(for: .milliseconds(500), scheduler: DispatchQueue.main, latest: true).map { _ in }.eraseToAnyPublisher(),
            $queued.map { _ in }.eraseToAnyPublisher(),
            $connecting.map { _ in }.eraseToAnyPublisher(),
        ]
        Publishers.MergeMany(inputs)
            .receive(on: DispatchQueue.main) // @Published sends before it stores
            .sink { [weak self] in self?.recompute() }
            .store(in: &bag)
        AppLock.shared.objectWillChange.sink { [weak self] in self?.objectWillChange.send() }.store(in: &bag) // accessFacts
        refreshFiles()
    }

    // MARK: Derived state

    /// Disk presence and free space change slowly: read on appear, on return to the app and when the list changes.
    func refreshFiles() {
        var present: [UUID: Bool] = [:]
        for m in machines.all + machines.missingDisk { present[m.id] = FileManager.default.fileExists(atPath: m.disk.path) }
        diskPresent = present
        free = readFree()
        freeAt = Date()
        recompute()
    }

    private func readFree() -> Int64 {
        (try? Machines.root.resourceValues(forKeys: [.volumeAvailableCapacityForImportantUsageKey]))?.volumeAvailableCapacityForImportantUsage ?? 0
    }

    private func recompute() {
        let all = machines.installing + machines.all + machines.missingDisk
        // New machines, and any whose disk was missing a moment ago (an install that has just finished), are looked at again.
        for m in all where diskPresent[m.id] != true { diskPresent[m.id] = FileManager.default.fileExists(atPath: m.disk.path) }
        if Date().timeIntervalSince(freeAt) > 10 { free = readFree(); freeAt = Date() }
        let now = ProcessInfo.processInfo.systemUptime
        var next: [UUID: ListRowState] = [:]
        for m in all { next[m.id] = computeState(m, now: now) }
        if next != rowStates { rowStates = next }
        // A prompt about a machine that has gone (an install that ended, a removal) goes with it.
        if let id = prompt?.machineID, !all.contains(where: { $0.id == id }), machine(id) == nil { prompt = nil }
        let open = owner.gate.phase == .open
        if open != gateOpen { gateOpen = open }
        // The overdue state comes from the clock: one wake-up when the 30 s are over, not a timer on the list.
        if owner.phase == .shuttingDown {
            if shutdownSince == nil { (shutdownSince, keptWaitingAt) = (Date(), nil) }
            if overdueTask == nil {
                overdueTask = Task { [weak self] in
                    try? await Task.sleep(nanoseconds: UInt64((SessionMachine.shutdownWait + 1) * 1e9))
                    guard !Task.isCancelled else { return }
                    self?.overdueTask = nil
                    self?.recompute()
                }
            }
        } else {
            if shutdownSince != nil { (shutdownSince, keptWaitingAt) = (nil, nil) }
            if let task = overdueTask { task.cancel(); overdueTask = nil }
        }
    }

    func machine(_ id: UUID) -> VirtualMachine? {
        #if DEBUG
        if let fixture = MachinesDebug.entries()?.first(where: { $0.id == id }) { return fixture.machine }
        #endif
        return (machines.all + machines.installing + machines.missingDisk).first { $0.id == id }
    }

    /// A machine the derived table has not seen yet (it was added a moment ago) is worked out at once, never shown as Off.
    func state(of machine: VirtualMachine) -> ListRowState {
        rowStates[machine.id] ?? computeState(machine, now: ProcessInfo.processInfo.systemUptime)
    }

    private func computeState(_ m: VirtualMachine, now: TimeInterval) -> ListRowState {
        if connecting == m.id, owner.core.machine != m.id { return .starting }
        return ListRow.state(machine: m, core: owner.core, gateCovered: owner.gate.covered, now: now,
                             install: LinuxInstaller.shared.queue.row(m.id),
                             files: RowFiles(diskPresent: m.install != nil || (diskPresent[m.id] ?? true), setupPasswordMissing: Self.passwordMissing(m)),
                             startQueued: queued == m.id, job: machines.jobs[m.id])
    }

    /// An open plan needs the account and its saved password is gone. Only a machine with such a plan asks the Keychain.
    private static func passwordMissing(_ m: VirtualMachine) -> Bool {
        guard m.install == nil, let plan = m.firstStart, plan.isOpen,
              let account = plan.steps.first(where: { $0.id == FirstStartPlan.accountStep }), account.status != .done, account.status != .skipped else { return false }
        return !FirstBootSecret.exists(m.id)
    }

    func display(_ machine: VirtualMachine, state: ListRowState? = nil) -> RowDisplay {
        var d = RowDisplay(state ?? self.state(of: machine), offLine: MachineText.offLine(machine), issue: machine.issue,
                           nameOf: { [weak self] in self?.machine($0)?.name }, waitingFor: queuedAfterName)
        if connecting == machine.id, owner.core.machine != machine.id { d.control = .cancel; d.controlLabel = "Cancel" }
        return d
    }

    /// The machine a queued start waits for.
    private var queuedAfterName: String? { owner.machine?.name }

    func lockContext(_ m: VirtualMachine, state: ListRowState) -> ConfigPolicy.Context {
        ConfigPolicy.Context(session: ConfigPolicy.phase(of: m.id, in: owner.core), installing: state.isInstall,
                             diskMissing: state == .diskMissing, isPad: Device.isPad)
    }

    // MARK: Gate rules

    func accessFacts(_ m: VirtualMachine) -> ListAccess.Facts {
        let held = owner.core.machine == m.id && owner.core.phase != .off
        return ListAccess.Facts(held: held, gateOpen: held && owner.gate.phase == .open,
                                approved: AppLock.shared.holds(m.requireFaceID), away: AppLock.shared.away, locked: rowStates[m.id] == .locked)
    }

    func pictureAllowed(_ m: VirtualMachine) -> Bool { ListAccess.pictureAllowed(accessFacts(m)) }

    /// Runs `body` once Face ID allows the list to do this. The same check the gate uses; the tests skip it.
    func guarded(_ action: ListAccess.Action, _ m: VirtualMachine, _ body: @escaping () -> Void) {
        guard ListAccess.needsFaceID(action, accessFacts(m)) else { body(); return }
        Task {
            if SessionGate.Check.for(environment: ProcessInfo.processInfo.environment) == .skippedForTest { body(); return }
            if await AppLock.shared.ensure(m.name, rule: m.requireFaceID) { body() } else { say(MachineText.faceIDNeeded) }
        }
    }

    // MARK: Messages and presenting

    /// One transient message for the whole app, shown over the root and gone after a few seconds.
    func say(_ text: String, showFiles: URL? = nil) {
        let t = Toast(text: text, showFiles: showFiles)
        toast = t
        toastTask?.cancel()
        toastTask = Task { [weak self] in
            try? await Task.sleep(nanoseconds: 5_000_000_000)
            guard !Task.isCancelled, self?.toast?.id == t.id else { return }
            self?.toast = nil
        }
    }

    func dismissToast() { toast = nil }

    private var sheetOpen: Bool {
        showInstall || installing != nil || showSettings || showVault || showStorage || showNotices || owner.showDetails || (prompt?.isSheet ?? false)
    }

    private func dismissSheets() {
        showInstall = false; installing = nil; showSettings = false; showVault = false; showStorage = false; showNotices = false
        owner.showDetails = false
        if prompt?.isSheet == true { prompt = nil }
    }

    /// Runs after any open sheet has gone: an alert or a cover cannot show behind one.
    private func afterSheets(_ body: @escaping () -> Void) {
        guard sheetOpen else { body(); return }
        dismissSheets()
        DispatchQueue.main.asyncAfter(deadline: .now() + 0.6) { body() }
    }

    func present(_ p: MachinePrompt) { afterSheets { [weak self] in self?.prompt = p } }

    func openStorage() { afterSheets { [weak self] in self?.showStorage = true } }

    /// Opens the session screen: a start, or the return to a machine that runs.
    func show(_ m: VirtualMachine) { afterSheets { [weak self] in self?.running = m } }

    // MARK: Start

    func start(_ m: VirtualMachine) {
        if let refusal = machines.startRefusal(m.id) { starter.drop(m.id); say(refusal.message); return }
        if let other = connecting, other != m.id { say(MachineText.startingFirst(machine(other)?.name ?? m.name)); return }
        if let other = queued, other != m.id { say(MachineText.startingFirst(machine(other)?.name ?? m.name)); return }
        if let held = owner.core.machine, owner.phase != .off {
            if held == m.id { show(m) } else { otherIsRunning(held: held, next: m) }
            return
        }
        let free = readFree()
        if GuestMemory.plan(m, free: free).ramMB < 1024 { starter.drop(m.id); present(.lowSpace(free: free)); return }
        let live = probe.isLive()
        if !live, probe.needsSetup() { starter.drop(m.id); afterSheets { JITCoordinator.shared.showSetup = true }; return }
        dismissSheets()
        starter.begin(m)
        if live {
            starter.live(for: m.id)
            show(m)
            return
        }
        connect(then: m)
    }

    private func otherIsRunning(held: UUID, next: VirtualMachine) {
        switch owner.phase {
        case .booting, .running, .firstStartSetup, .updatingAdditions:
            present(.otherRunning(running: held, next: next.id))
        case .starting:
            say(MachineText.stillStarting(machine(held)?.name ?? "The machine"))
        case .stopped, .failed:
            owner.screenDisappeared(held) // the stopped card has nobody to read it: end it
            start(next)
        case .shuttingDown, .forceStopped:
            queueStart(next, after: held)
        case .off:
            start(next)
        }
    }

    /// Readiness connect, then the session. The loop follows the readiness machine to a terminal state; it never times it.
    /// The start screen says why a connect failed, so nothing is saved on the machine.
    private func connect(then m: VirtualMachine) {
        guard connecting == nil else { return }
        connecting = m.id
        hold()
        waitTask?.cancel()
        waitTask = Task { [weak self] in
            if await self?.probe.prepare(m.id) == true { try? await Task.sleep(nanoseconds: 1_000_000_000) } // the note is read first
            guard !Task.isCancelled, self?.connecting == m.id else { return }
            self?.probe.begin()
            while !Task.isCancelled {
                try? await Task.sleep(nanoseconds: 150_000_000)
                guard let self, self.connecting == m.id else { return }
                if self.probe.isLive() {
                    self.connecting = nil
                    self.starter.live(for: m.id)
                    self.show(m)
                    return
                }
                self.starter.connect(self.probe.phase(), for: m.id)
                if self.probe.progressing() { continue }
                // Idle with no JIT: the connect ended without it (failed, cancelled, or refused).
                self.connecting = nil
                if self.probe.cancelled() { self.starter.drop(m.id); return }
                if self.starter.progress?.failure == nil { self.starter.connect(.failed(.other("The attach ended with no JIT region.")), for: m.id) }
                return
            }
        }
    }

    private func queueStart(_ next: VirtualMachine, after held: UUID) {
        dismissSheets()
        starter.begin(next, after: machine(held))
        queued = next.id
        hold()
        waitTask?.cancel()
        waitTask = Task { [weak self] in
            var elapsed = 0.0
            while !Task.isCancelled {
                try? await Task.sleep(nanoseconds: 200_000_000)
                elapsed += 0.2
                guard let self, self.queued == next.id else { return }
                switch self.owner.phase {
                case .off:
                    self.queued = nil
                    self.start(next)
                    return
                case .shuttingDown, .forceStopped:
                    break // the row of the first machine offers Force Stop after 30 s
                case .stopped, .failed:
                    self.owner.screenDisappeared(held)
                default: // the power key did not take: the guest is not ready for it
                    if elapsed > 3 {
                        self.queued = nil
                        self.starter.drop(next.id)
                        self.say(MachineText.stillStarting(self.machine(held)?.name ?? "The machine"))
                        self.present(.forceStop(held))
                        return
                    }
                }
            }
        }
    }

    func shutDownAndStart(next: UUID) {
        guard let m = machine(next), let held = owner.core.machine else { return }
        guard let heldMachine = machine(held) else { return }
        guarded(.shutDown, heldMachine) { [weak self] in
            guard let self else { return }
            self.owner.requestShutdown()
            self.queueStart(m, after: held)
        }
    }

    /// Cancel on a waiting row.
    func cancelWait(_ id: UUID) {
        guard Date() >= heldUntil else { return } // the control changed under the finger a moment ago
        endWait(id)
    }

    private func endWait(_ id: UUID) {
        guard queued == id || connecting == id else { return }
        if queued == id { queued = nil }
        if connecting == id { connecting = nil; probe.cancel() }
        waitTask?.cancel()
        starter.drop(id)
    }

    // MARK: Start screen

    /// Cancel before Linux runs: the wait goes, or the screen of a session that has not booted.
    func abandonStart(_ id: UUID, way: StartProgress.CancelWay) {
        endWait(id)
        if way != .wait, running?.id == id { running = nil }
        starter.drop(id)
    }

    /// Cancel after the boot, once confirmed.
    func forceStartStop(_ id: UUID) {
        if owner.core.machine == id { owner.forceStop() }
        if running?.id == id { running = nil }
        starter.drop(id)
    }

    func retryStart(_ m: VirtualMachine) {
        if owner.core.machine == m.id, owner.phase == .failed { owner.restart(); return }
        endWait(m.id) // a VPN connect that stalled still waits
        starter.drop(m.id)
        start(m)
    }

    /// Another full wait before Force Stop is offered again.
    func keepWaiting() {
        overdueTask?.cancel()
        overdueTask = nil
        keptWaitingAt = Date()
        owner.keepWaiting()
    }

    /// The Start control becomes Cancel: ignore taps for a moment so a double tap does not cancel.
    private func hold() { heldUntil = Date().addingTimeInterval(0.5) }

    /// Shut Down and Force Stop go back to the list: its card shows the wait.
    /// `id`: the machine the question was about. Another one can hold the session by the time of the answer.
    func shutDown(_ id: UUID?) {
        guard let id, owner.core.machine == id else { return }
        owner.requestShutdown()
        running = nil
    }

    func forceStop(_ id: UUID?) {
        guard let id, owner.core.machine == id else { return }
        owner.forceStop()
        running = nil
    }

    /// The Machines button of a running machine. Linux keeps running, unless the machine says otherwise.
    func leave() {
        guard let m = owner.current else { running = nil; return }
        MachinePreview.saveNow(for: m) // the card shows what was just left
        switch m.onClose ?? .keepRunning {
        case .keepRunning: afterSheets { [weak self] in self?.running = nil }
        case .askMe: present(.leave(m.id))
        case .shutDown: afterSheets { [weak self] in self?.shutDown(m.id) }
        }
    }

    /// Restart Linux with the saved settings.
    func restart(_ m: VirtualMachine) { afterSheets { [weak self] in self?.shutDownAndStart(next: m.id) } }

    func askShutDown(_ m: VirtualMachine) { guarded(.shutDown, m) { [weak self] in self?.present(.shutDown(m.id)) } }
    func askForceStop(_ m: VirtualMachine) { guarded(.forceStop, m) { [weak self] in self?.present(.forceStop(m.id)) } }

    // MARK: Row actions

    func perform(_ control: ListRowState.Control, on m: VirtualMachine) {
        switch control {
        case .start: start(m)
        case .show, .unlock:
            if state(of: m) == .setupNeedsAttention { present(.setupNotFinished(m.id)) } else { show(m) }
        case .cancel: cancelWait(m.id)
        case .forceStop: askForceStop(m)
        case .cancelInstallation: present(.cancelInstall(m.id))
        case .resume:
            if m.install?.failure != nil { _ = LinuxInstaller.shared.retry(m.id) } else { LinuxInstaller.shared.resume(m.id) }
        case .remove: present(.remove(m.id))
        case .fix(let fix):
            switch fix {
            case .details: present(.details(m.id))
            case .freeUpSpace: openStorage()
            case .start, .tryAgain: machines.clearIssue(of: m.id); start(m)
            case .changeAccountDetails: present(.setupNotFinished(m.id))
            case .show: if state(of: m) == .setupNeedsAttention { present(.setupNotFinished(m.id)) } else { show(m) }
            case .restartNow, .fixFolders: start(m) // a machine that runs is only shown
            }
        case .none: break
        }
    }

    // MARK: Machine changes

    func rename(_ id: UUID, to name: String) {
        let trimmed = name.trimmingCharacters(in: .whitespacesAndNewlines)
        guard MachineName.problem(trimmed) == nil, var m = machine(id) else { return }
        m.name = trimmed
        machines.update(m)
    }

    func duplicate(_ id: UUID, name: String) {
        let trimmed = name.trimmingCharacters(in: .whitespacesAndNewlines)
        guard MachineName.problem(trimmed) == nil else { return }
        Task { [weak self] in
            do { _ = try await Machines.shared.duplicate(id, name: trimmed) } catch let refusal as MachineGuard.Refusal {
                self?.say(refusal.message)
            } catch {} // anything else is a notice from Machines
        }
    }

    func remove(_ id: UUID, mode: RemoveMode) {
        guard let m = machine(id) else { return }
        do {
            let kept = try machines.remove(id, mode: mode)
            if selection == id { selection = nil }
            say(mode == .keepFiles ? MachineText.keptToast(m.name) : MachineText.deletedToast(m.name), showFiles: mode == .keepFiles ? kept : nil)
            refreshFiles()
        } catch let refusal as MachineGuard.Refusal {
            TuxLog.log("machines", "remove of \(m.name) refused: \(refusal)")
            say(refusal.message)
        } catch {
            TuxLog.log("machines", "remove of \(m.name) failed: \(error)")
            say(MachineText.removeFailed(m.name))
        }
    }

    func rescan() {
        let found = machines.rescan()
        if found == 0 { say(MachineText.noneFound) }
        refreshFiles()
    }

    func openInFiles(_ url: URL) {
        // Files opens at a folder with shareddocuments://
        if let link = URL(string: "shareddocuments://" + url.path) { UIApplication.shared.open(link) }
    }
}
