// SPDX-License-Identifier: GPL-2.0-or-later
import SwiftUI

/// The Installing page of one machine, as a sheet (design 3.5 to 3.8). It follows the install queue.
struct NewMachineInstalling: View {
    let id: UUID
    @ObservedObject private var installer = LinuxInstaller.shared
    @ObservedObject private var machines = Machines.shared
    @ObservedObject private var c = MachinesController.shared
    @Environment(\.dismiss) private var dismiss
    @State private var confirmCancel = false

    private var machine: VirtualMachine? { (machines.installing + machines.all).first { $0.id == id } }

    private var facts: InstallingModel.Facts {
        var f = InstallingModel.Facts()
        let q = installer.queue
        f.row = q.row(id) ?? (machine?.install == nil && machine != nil ? .ready : nil)
        f.phase = q.phase(id)
        f.checking = q.job(for: id)?.phase == .checking
        f.received = q.received(id)
        f.total = q.entries[id]?.state.image.downloadBytes ?? machine?.install?.image.downloadBytes ?? 0
        f.fraction = q.fraction(id)
        f.name = machine?.name ?? ""
        f.otherName = { other in machines.installing.first { $0.id == other }?.name }
        f.device = Device.name
        return f
    }

    var body: some View {
        NavigationStack {
            if let machine {
                let lines = InstallingModel.lines(facts)
                NewMachineInstallingBody(
                    name: machine.name, lines: lines,
                    desktop: machine.firstStart?.desktop != nil && machine.firstStart?.desktop != FirstStartPlan.Desktop.none,
                    savedPassword: lines.ready && machine.firstStart?.isOpen == true && FirstBootSecret.exists(machine.id),
                    mobileData: Binding(get: { installer.queue.mobileOK.contains(id) }, set: { installer.setMobileData(id, $0) }), offered: installer.cancelInfo(id)?.offered ?? false,
                    pause: { installer.pause(id) }, resume: { installer.resume(id) }, retry: { _ = installer.retry(id) },
                    freeUp: { c.openStorage() }, cancel: { confirmCancel = true },
                    start: { if machine.firstStart?.isOpen != true { SetupHint.request(machine.id) }; dismiss(); c.start(machine) })
                .navigationTitle(machine.name)
                .navigationBarTitleDisplayMode(.inline)
                .toolbar { ToolbarItem(placement: .cancellationAction) { Button("Hide") { dismiss() } } }
                .modifier(CancelInstallAlert(name: machine.name, info: installer.cancelInfo(id), isPresented: $confirmCancel) { deleteFile in
                    installer.cancel(id, deleteFile: deleteFile)
                    dismiss()
                })
            } else {
                ContentUnavailableView("Machine Removed", systemImage: "trash")
                    .toolbar { ToolbarItem(placement: .cancellationAction) { Button("Done") { dismiss() } } }
            }
        }
        .presentationDetents([.large])
    }
}

/// The page without the queue, so each state has a preview and a screenshot.
struct NewMachineInstallingBody: View {
    let name: String
    let lines: InstallingLines
    var desktop = false
    var savedPassword = false
    @Binding var mobileData: Bool
    var offered = true
    var pause: () -> Void = {}
    var resume: () -> Void = {}
    var retry: () -> Void = {}
    var freeUp: () -> Void = {}
    var cancel: () -> Void = {}
    var start: () -> Void = {}

    private var hasButtons: Bool { lines.action != .none || lines.freeUpSpace || (offered && !lines.ready && !lines.stopping) }

    var body: some View {
        List {
            Section {
                VStack(alignment: .leading, spacing: 12) {
                    Text(lines.stage).font(.title3.weight(.semibold))
                    if !lines.ready {
                        ProgressView(value: min(max(lines.fraction, 0), 1))
                            .accessibilityLabel("Installation progress")
                            .accessibilityValue("\(Int(lines.fraction * 100)) percent")
                    }
                    if let detail = lines.detail { Text(detail).monospacedDigit().foregroundStyle(.secondary) }
                    if let reason = lines.reason { Text(reason).foregroundStyle(.secondary) }
                    if let failure = lines.failure {
                        Label { Text(failure) } icon: { Image(systemName: "exclamationmark.triangle.fill").foregroundStyle(.orange) }
                    }
                }
                .padding(.vertical, 4)
                .accessibilityElement(children: .combine)
            } footer: {
                if lines.ready { if savedPassword { Text("Face ID protects the saved password.") } } else { Text(InstallingModel.firstStartLine(desktop: desktop)) }
            }

            if !lines.ready && !lines.stopping {
                Section {
                    Toggle("Allow Mobile Data", isOn: $mobileData)
                } footer: {
                    Text("Downloads wait for Wi-Fi unless this is on.")
                }
            }

            if hasButtons { Section {
                switch lines.action {
                case .pause: Button("Pause", action: pause)
                case .resume: Button("Resume", action: resume)
                case .retry(let label): Button(label, action: retry)
                case .none: EmptyView()
                }
                if lines.freeUpSpace { Button(MachineText.freeUp, action: freeUp) }
                if offered, !lines.ready, !lines.stopping {
                    Button("Cancel Installation", role: .destructive, action: cancel)
                }
            } }
        }
        .safeAreaInset(edge: .bottom) {
            if lines.ready {
                Button(action: start) { Text("Start").frame(maxWidth: .infinity) }
                    .tuxProminent()
                    .dynamicTypeSize(...DynamicTypeSize.accessibility1)
                    .controlSize(.large)
                    .padding(.horizontal, 16)
                    .padding(.vertical, 8)
                    .frame(maxWidth: .infinity)
                    .background(.bar, ignoresSafeAreaEdges: .bottom)
            }
        }
    }
}

/// Cancel the Installation? (SHARED 3.2): the texts of the Machines screens, as they are.
struct CancelInstallAlert: ViewModifier {
    let name: String
    let info: InstallCancelInfo?
    @Binding var isPresented: Bool
    /// Called with whether the downloaded file goes too.
    var confirm: (Bool) -> Void

    func body(content: Content) -> some View {
        content.alert(MachineText.cancelInstallTitle, isPresented: $isPresented) {
            Button(MachineText.keepFile) { confirm(false) }
            Button(MachineText.deleteFile, role: .destructive) { confirm(true) }
                .disabled(info?.canDeleteFile == false)
            Button(MachineText.keepInstalling, role: .cancel) {}
        } message: {
            Text(MachineText.cancelInstallMessage(name, half: info?.halfMadeDisk == true) + (info?.canDeleteFile == false ? " " + MachineText.fileNeeded : ""))
        }
    }
}
