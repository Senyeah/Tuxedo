// SPDX-License-Identifier: GPL-2.0-or-later
import SwiftUI

/// The install of one machine, as a sheet over the list. The machine's page shows the same body.
struct NewMachineInstalling: View {
    let id: UUID
    @ObservedObject private var machines = Machines.shared
    @Environment(\.dismiss) private var dismiss

    var body: some View {
        NavigationStack {
            if let machine = (machines.installing + machines.all).first(where: { $0.id == id }) {
                MachineInstallBody(machine: machine, rows: false, left: { dismiss() })
                    .navigationBarTitleDisplayMode(.inline)
                    .toolbar { ToolbarItem(placement: .cancellationAction) { Button("Hide") { dismiss() } } }
            } else {
                ContentUnavailableView("Machine Removed", systemImage: "trash")
                    .toolbar { ToolbarItem(placement: .cancellationAction) { Button("Done") { dismiss() } } }
            }
        }
        .presentationDetents([.large])
    }
}

/// The values of the rows under a download.
struct InstallRows: Equatable {
    var id: UUID
    var hardware: String
    var folders: String
    var network: String
}

/// The page without the queue, so each state has a preview and a screenshot.
struct NewMachineInstallingBody: View {
    let name: String
    let lines: InstallingLines
    var savedPassword = false
    @Binding var mobileData: Bool
    var offered = true
    var secondsLeft: Int?
    /// "Wi-Fi" while bytes move.
    var network: String?
    var rows: InstallRows?
    var pause: () -> Void = {}
    var resume: () -> Void = {}
    var retry: () -> Void = {}
    var freeUp: () -> Void = {}
    var cancel: () -> Void = {}
    var start: () -> Void = {}
    @Environment(\.dynamicTypeSize) private var type

    private var cancels: Bool { offered && !lines.ready && !lines.stopping }
    /// Bytes go on the stage's line; any other detail has its own.
    private var headline: String {
        guard lines.action == .pause || lines.action == .resume, let detail = lines.detail else { return lines.stage }
        return "\(lines.stage), \(detail)"
    }

    var body: some View {
        List {
            Section {
                VStack(alignment: .leading, spacing: 14) {
                    VStack(alignment: .leading, spacing: 4) {
                        Text(name).font(.title.weight(.bold)).accessibilityAddTraits(.isHeader)
                        Text(headline).monospacedDigit().foregroundStyle(.secondary)
                        if headline == lines.stage, let detail = lines.detail { Text(detail).foregroundStyle(.secondary) }
                        if let reason = lines.reason { Text(reason).foregroundStyle(.secondary) }
                        if savedPassword { Text("The password is in the Keychain behind Face ID.").font(.footnote).foregroundStyle(.secondary) }
                    }
                    .accessibilityElement(children: .combine)
                    if let failure = lines.failure {
                        Label { Text(failure) } icon: { Image(systemName: "exclamationmark.triangle.fill").foregroundStyle(.orange) }
                    }
                    if !lines.ready {
                        VStack(spacing: 6) {
                            ProgressView(value: min(max(lines.fraction, 0), 1))
                                .accessibilityLabel("Installation progress")
                                .accessibilityValue("\(Int(lines.fraction * 100)) percent")
                            if secondsLeft != nil || network != nil {
                                HStack {
                                    Text(secondsLeft.map(TransferRate.text) ?? "")
                                    Spacer(minLength: 8)
                                    Text(network ?? "")
                                }
                                .font(.footnote).foregroundStyle(.secondary).monospacedDigit()
                            }
                        }
                    }
                    buttons
                }
                .fixedSize(horizontal: false, vertical: true)
            }
            .listRowBackground(Color.clear)
            .listRowInsets(EdgeInsets(top: 0, leading: 4, bottom: 0, trailing: 4))

            if !lines.ready && !lines.stopping {
                Section { Toggle("Use Mobile Data", isOn: $mobileData) }
            }

            if let rows {
                Section {
                    row("Hardware", rows.hardware, "cpu", .hardware, rows.id)
                    row("Folders", rows.folders, "folder", .folders, rows.id)
                    row("Network", rows.network, "globe", .network, rows.id)
                }
            }
        }
        .safeAreaInset(edge: .bottom) {
            if lines.ready { ActionBar { WideButton("Start", symbol: "bolt.fill", action: start) } }
        }
    }

    @ViewBuilder private var buttons: some View {
        let layout = type.isAccessibilitySize ? AnyLayout(VStackLayout(spacing: 8)) : AnyLayout(HStackLayout(spacing: 10))
        if lines.action != .none || cancels {
            layout {
                switch lines.action {
                case .pause: WideButton("Pause", kind: .plain, action: pause)
                case .resume: WideButton("Resume", kind: .plain, action: resume)
                case .retry(let label): WideButton(label, kind: .plain, action: retry)
                case .none: EmptyView()
                }
                if cancels { WideButton("Cancel", kind: .destructive, action: cancel) }
            }
        }
        if lines.freeUpSpace { WideButton(MachineText.freeUp, kind: .plain, action: freeUp) }
    }

    private func row(_ title: String, _ value: String, _ symbol: String, _ route: MachineRoute, _ id: UUID) -> some View {
        NavigationLink { MachineRoutePage(route: route, id: id) } label: {
            LabeledContent { Text(value) } label: { Label(title, systemImage: symbol) }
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
