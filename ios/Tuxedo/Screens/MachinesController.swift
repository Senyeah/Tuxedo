// SPDX-License-Identifier: GPL-2.0-or-later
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
        }
    }
}

/// The actions behind the Machines screens. The session screen is still the present SessionView, shown by RootView
/// while `running` is set.
@MainActor
final class MachinesController: ObservableObject {
    static let shared = MachinesController()

    @Published var running: VirtualMachine?
    @Published var prompt: MachinePrompt?
    @Published var showInstall = false
    @Published var showSettings = false
    @Published var showAddExisting = false
    /// The present MachineSettingsView, until Configuration is rebuilt.
    @Published var configure: UUID?
    /// A start waits for this machine's session to end.
    @Published private(set) var queued: UUID?
    /// A start waits for the JIT connect (Readiness).
    @Published private(set) var connecting: UUID?
    @Published var toast: Toast?

    struct Toast: Equatable, Identifiable {
        var id = UUID()
        var text: String
        var showFiles: URL?
    }

    private var waitTask: Task<Void, Never>?
    private let machines = Machines.shared
    private let owner = SessionOwner.shared

    func machine(_ id: UUID) -> VirtualMachine? {
        #if DEBUG
        if let fixture = MachinesDebug.entries()?.first(where: { $0.id == id }) { return fixture.machine }
        #endif
        return (machines.all + machines.installing + machines.missingDisk).first { $0.id == id }
    }

    var freeBytes: Int64 {
        (try? Machines.root.resourceValues(forKeys: [.volumeAvailableCapacityForImportantUsageKey]))?.volumeAvailableCapacityForImportantUsage ?? 0
    }

    // MARK: Row state

    func state(of machine: VirtualMachine) -> ListRowState {
        if connecting == machine.id, owner.core.machine != machine.id { return .starting }
        return machines.rowState(for: machine, startQueued: queued == machine.id)
    }

    func display(_ machine: VirtualMachine, state: ListRowState? = nil) -> RowDisplay {
        let s = state ?? self.state(of: machine)
        var d = RowDisplay(s, issue: machine.issue, nameOf: { [weak self] in self?.machine($0)?.name ?? "another machine" },
                           waitingFor: owner.machine?.name)
        if connecting == machine.id, owner.core.machine != machine.id { d.control = .cancel; d.controlLabel = "Cancel" }
        return d
    }

    // MARK: Start

    func start(_ m: VirtualMachine) {
        if let refusal = machines.startRefusal(m.id) {
            toast = Toast(text: refusal.message)
            return
        }
        if let held = owner.core.machine, owner.phase != .off {
            if held == m.id { show(m) } else { prompt = .otherRunning(running: held, next: m.id) }
            return
        }
        let free = freeBytes
        if GuestMemory.plan(m, free: free).ramMB < 1024 {
            prompt = .lowSpace(free: free)
            return
        }
        let readiness = Readiness.shared
        if readiness.isLive { show(m); return }
        if readiness.silentCheck == .needsSetup { JITCoordinator.shared.showSetup = true; return }
        connect(then: m)
    }

    /// Opens the session screen: a start, or the return to a machine that runs.
    func show(_ m: VirtualMachine) { running = m }

    private func connect(then m: VirtualMachine) {
        guard connecting == nil else { return }
        connecting = m.id
        let readiness = Readiness.shared
        readiness.connect()
        waitTask?.cancel()
        waitTask = Task { [weak self] in
            var waited = 0.0
            while !Task.isCancelled, waited < 180 {
                try? await Task.sleep(nanoseconds: 300_000_000)
                waited += 0.3
                guard let self, self.connecting == m.id else { return }
                if readiness.isLive { self.connecting = nil; self.show(m); return }
                if waited > 1, !readiness.machine.connect.isActive { break }
            }
            guard let self, self.connecting == m.id, !Task.isCancelled else { return }
            self.connecting = nil
            if !readiness.isLive {
                self.machines.setIssue(.other, detail: "Linux could not get permission to run. Open Settings, then Set Up Linux.", of: m.id)
            }
        }
    }

    /// Cancel on a waiting row.
    func cancelWait(_ id: UUID) {
        if queued == id { queued = nil }
        if connecting == id { connecting = nil; Readiness.shared.cancelConnect() }
        waitTask?.cancel()
    }

    func shutDownAndStart(next: UUID) {
        guard let m = machine(next) else { return }
        owner.requestShutdown()
        queued = next
        waitTask?.cancel()
        waitTask = Task { [weak self] in
            while !Task.isCancelled {
                try? await Task.sleep(nanoseconds: 200_000_000)
                guard let self, self.queued == next else { return }
                if self.owner.phase == .off {
                    self.queued = nil
                    self.start(m)
                    return
                }
            }
        }
    }

    func shutDown() { owner.requestShutdown() }
    func forceStop() { owner.forceStop() }

    // MARK: Row actions

    func perform(_ control: ListRowState.Control, on m: VirtualMachine) {
        switch control {
        case .start: start(m)
        case .show, .unlock: show(m)
        case .cancel: cancelWait(m.id)
        case .forceStop: prompt = .forceStop(m.id)
        case .cancelInstallation: prompt = .cancelInstall(m.id)
        case .resume:
            if m.install?.failure != nil { _ = LinuxInstaller.shared.retry(m.id) } else { LinuxInstaller.shared.resume(m.id) }
        case .remove: prompt = .remove(m.id)
        case .fix(let fix):
            switch fix {
            case .details: prompt = .details(m.id)
            case .freeUpSpace: showSettings = true
            case .start, .tryAgain: machines.clearIssue(of: m.id); start(m)
            case .show, .restartNow, .changeAccountDetails, .fixFolders: show(m)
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
        Task { _ = try? await machines.duplicate(id, name: trimmed) } // a failure is a notice
    }

    func remove(_ id: UUID, mode: RemoveMode) {
        guard let m = machine(id) else { return }
        do {
            let kept = try machines.remove(id, mode: mode)
            toast = mode == .keepFiles ? Toast(text: MachineText.keptToast(m.name), showFiles: kept) : Toast(text: MachineText.deletedToast(m.name))
        } catch let refusal as MachineGuard.Refusal {
            toast = Toast(text: refusal.message)
        } catch {
            toast = Toast(text: "Could not remove “\(m.name)”. \(error.localizedDescription)")
        }
    }

    func rescan() {
        let found = machines.rescan()
        if found == 0 { toast = Toast(text: MachineText.noneFound) }
    }

    func openInFiles(_ url: URL) {
        // Files opens at a folder with shareddocuments://
        if let link = URL(string: "shareddocuments://" + url.path) { UIApplication.shared.open(link) }
    }
}
