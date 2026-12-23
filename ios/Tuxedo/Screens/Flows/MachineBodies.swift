// SPDX-License-Identifier: GPL-2.0-or-later
import SwiftUI

/// What a machine's page shows while the machine installs. It is a whole page: it scrolls by itself.
struct MachineInstallBody: View {
    let machine: VirtualMachine
    /// The links to the other pages; a sheet with no routes has none.
    var rows = true
    /// Called when Start or Cancel leaves the page, for a sheet to close.
    var left: () -> Void = {}
    @ObservedObject private var installer = LinuxInstaller.shared
    @ObservedObject private var machines = Machines.shared
    @ObservedObject private var c = MachinesController.shared
    @AppStorage("tux.cpus") private var globalCpus = 4
    @State private var confirmCancel = false
    @State private var rate = TransferRate()
    @State private var secondsLeft: Int?
    @State private var network: String?

    private var id: UUID { machine.id }

    private var facts: InstallingModel.Facts {
        var f = InstallingModel.Facts()
        let q = installer.queue
        f.row = q.row(id) ?? (machine.install == nil ? .ready : nil)
        f.phase = q.phase(id)
        f.checking = q.job(for: id)?.phase == .checking
        f.received = q.received(id)
        f.total = q.entries[id]?.state.image.downloadBytes ?? machine.install?.image.downloadBytes ?? 0
        f.fraction = q.fraction(id)
        f.name = machine.name
        f.otherName = { other in machines.installing.first { $0.id == other }?.name }
        f.device = Device.name
        return f
    }

    var body: some View {
        let lines = InstallingModel.lines(facts)
        NewMachineInstallingBody(
            name: machine.name, lines: lines,
            savedPassword: lines.ready && machine.firstStart?.isOpen == true && FirstBootSecret.exists(id),
            mobileData: Binding(get: { installer.queue.mobileOK.contains(id) }, set: { installer.setMobileData(id, $0) }),
            offered: installer.cancelInfo(id)?.offered ?? false, secondsLeft: secondsLeft, network: network,
            rows: rows ? summary : nil,
            pause: { installer.pause(id) }, resume: { installer.resume(id) }, retry: { _ = installer.retry(id) },
            freeUp: { c.openStorage() }, cancel: { confirmCancel = true },
            start: { if machine.firstStart?.isOpen != true { SetupHint.request(id) }; left(); c.start(machine) })
        .task(id: id) { await measure() }
        .modifier(CancelInstallAlert(name: machine.name, info: installer.cancelInfo(id), isPresented: $confirmCancel) { deleteFile in
            installer.cancel(id, deleteFile: deleteFile)
            if c.selection == id { c.selection = nil } // its page has nothing left to show
            left()
        })
    }

    private var summary: InstallRows {
        let ssh = (machine.forwards ?? []).contains { $0.enabled && $0.guestPort == 22 }
        let ports = machine.forwards?.count ?? 0
        let cpus = machine.cpuCount(fallback: globalCpus)
        return InstallRows(id: machine.id, hardware: "\(cpus) processor\(cpus == 1 ? "" : "s"), \(MemoryAmount.text(machine.ramMB)) GB",
                           folders: (machine.folders?.isEmpty ?? true) ? "None" : "\(machine.folders?.count ?? 0)",
                           network: ssh ? "SSH on" : ports == 0 ? "SSH off" : "\(ports) port\(ports == 1 ? "" : "s")")
    }

    /// Samples each second, so a stalled download shows no time.
    private func measure() async {
        rate.reset()
        while !Task.isCancelled {
            let moving: Bool
            if case .downloading = installer.queue.row(id), installer.queue.job(for: id)?.phase != .checking { moving = true } else { moving = false }
            if moving { rate.add(installer.queue.received(id), at: ProcessInfo.processInfo.systemUptime) } else { rate.reset() }
            secondsLeft = moving ? rate.secondsLeft(total: facts.total) : nil
            network = moving ? Self.networkName(Readiness.shared.networkSituation) : nil
            try? await Task.sleep(nanoseconds: 1_000_000_000)
        }
    }

    private static func networkName(_ n: NetworkSituation) -> String? {
        switch n {
        case .wifi: return "Wi-Fi"
        case .cellularOnly: return "Mobile Data"
        case .wired: return "Ethernet"
        case .offline: return nil
        }
    }
}

/// What a machine's page shows while its first start runs, or stopped half way. It is a whole page.
struct MachineSetupBody: View {
    let machine: VirtualMachine
    @ObservedObject private var owner = SessionOwner.shared
    @ObservedObject private var session = SessionOwner.shared.firstStart

    var body: some View {
        if owner.machine?.id == machine.id, session.runner != nil {
            LiveSetup(session: session, showConsole: showConsole, forceStop: { owner.forceStop() },
                      restart: { FirstStartHost.restartGuest(owner) })
        } else {
            SavedSetup(machine: machine)
        }
    }

    private func showConsole() {
        session.hidePanel()
        owner.consoleChoice = .console
        if owner.showDetails { owner.showDetails = false } else { MachinesController.shared.show(machine) }
    }
}
