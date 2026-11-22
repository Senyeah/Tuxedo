// SPDX-License-Identifier: GPL-2.0-or-later
import SwiftUI

/// One machine: its values, Start, and the way to Configuration (2-control-centre 3.8).
struct MachinePage: View {
    let id: UUID
    @ObservedObject private var c = MachinesController.shared
    @ObservedObject private var machines = Machines.shared
    @ObservedObject private var owner = SessionOwner.shared
    @AppStorage("tux.cpus") private var globalCpus = 4

    var body: some View {
        if let m = c.machine(id) {
            let state = pageState(m)
            let display = c.display(m, state: state)
            MachinePageBody(machine: m, state: state, display: display, cpus: m.cpuCount(fallback: globalCpus))
        } else {
            ContentUnavailableView("Select a machine", systemImage: "terminal")
        }
    }

    private func pageState(_ m: VirtualMachine) -> ListRowState {
        #if DEBUG
        if let fixed = MachinesDebug.entries()?.first(where: { $0.id == m.id })?.fixed { return fixed }
        #endif
        return c.state(of: m)
    }
}

struct MachinePageBody: View {
    let machine: VirtualMachine
    let state: ListRowState
    let display: RowDisplay
    let cpus: Int
    @ObservedObject private var c = MachinesController.shared

    private var locked: Bool { state.holdsSession }
    private var free: Int64 { c.freeBytes }

    var body: some View {
        Form {
            Section {
                picture
                    .listRowInsets(EdgeInsets())
                    .listRowBackground(Color.clear)
                HStack(spacing: 8) {
                    if display.spinner { ProgressView().controlSize(.small) }
                    else if let symbol = display.symbol { Image(systemName: symbol).foregroundStyle(display.color) }
                    Text(display.text).foregroundStyle(display.tone == .plain ? Color.secondary : display.color)
                }
                if let progress = display.progress { ProgressView(value: progress) }
            }
            issueBox
            if state.isInstall { installSection } else { machineSection }
        }
        .textCase(nil)
        .navigationTitle(machine.name)
        .navigationBarTitleDisplayMode(.inline)
        .toolbar {
            ToolbarItem(placement: .topBarTrailing) {
                Menu { MachineMenu(machine: machine, state: state) } label: { Label("More", systemImage: "ellipsis") }
            }
            ToolbarItemGroup(placement: .bottomBar) { bottom }
        }
    }

    // MARK: Parts

    private var picture: some View {
        ZStack {
            MachinePicture(machine: machine)
            if state == .diskMissing {
                Rectangle().fill(.quaternary)
                Text("The disk file is missing").font(.subheadline).foregroundStyle(.secondary)
            }
        }
        .aspectRatio(16.0 / 10.0, contentMode: .fit)
        .frame(maxWidth: 560)
        .clipShape(RoundedRectangle(cornerRadius: 12, style: .continuous))
        .frame(maxWidth: .infinity)
        .accessibilityLabel(machine.lastUsed.map { "Last picture of \(machine.name), taken " + $0.formatted(date: .numeric, time: .omitted) } ?? "No picture yet")
    }

    @ViewBuilder private var issueBox: some View {
        if let issue = machine.issue, issue.showing, !state.isInstall {
            Section {
                Label {
                    Text(MachineText.reason(issue.reason, detail: issue.detail))
                } icon: { Image(systemName: "exclamationmark.triangle.fill").foregroundStyle(.orange) }
                if let fix = issue.fix {
                    Button(MachineText.fixLabel(fix)) { c.perform(.fix(fix), on: machine) }
                }
                if issue.dismissable { Button("Dismiss") { Machines.shared.dismissIssue(of: machine.id) } }
            }
        }
    }

    @ViewBuilder private var installSection: some View {
        Section {
            Button("Show Progress") { c.showInstall = true }
        }
    }

    @ViewBuilder private var machineSection: some View {
        Section("Machine") {
            LabeledContent("System", value: machine.osName ?? "Linux")
            LabeledContent("Account", value: machine.user)
            valueRow("Memory", MemoryAmount.text(machine.ramMB) + " GB", footer: memoryPlan)
            valueRow("Processors", "\(cpus)")
            if state != .diskMissing {
                destination("Disk") { LabeledContent("Disk", value: "\(Self.gb(machine.bytesUsed)) used of \(Self.gb(machine.logicalDiskBytes))") }
                destination("Shared Folders") { LabeledContent("Shared Folders", value: "\(machine.folders?.count ?? 0)") }
                destination("Tuxedo Additions") { LabeledContent("Tuxedo Additions", value: machine.additionsReport == nil ? "Not installed" : "Installed") }
            }
        }
        if state != .diskMissing {
            Section {
                if locked {
                    Button("Configure") {}.disabled(true)
                } else {
                    Button("Configure") { c.configure = machine.id }
                }
            } footer: { if locked { Text("Shut down this machine to change this.") } }
        }
    }

    static func gb(_ bytes: Int64) -> String { String(format: "%.1f GB", Double(max(bytes, 0)) / Double(1 << 30)) }

    private var memoryPlan: String? {
        let plan = GuestMemory.plan(machine, free: free)
        guard Int(plan.ramMB) < machine.ramMB, plan.ramMB >= 1024 else { return nil }
        return "With \(ByteText.string(free)) free, this machine starts with \(MemoryAmount.text(Int(plan.ramMB))) GB."
    }

    @ViewBuilder private func valueRow(_ title: String, _ value: String, footer: String? = nil) -> some View {
        VStack(alignment: .leading, spacing: 4) {
            if locked {
                LabeledContent {
                    HStack(spacing: 6) { Text(value); Image(systemName: "lock.fill").accessibilityLabel("Locked while the machine runs") }
                } label: { Text(title) }
            } else {
                Button { c.configure = machine.id } label: {
                    LabeledContent(title) { HStack(spacing: 6) { Text(value); Image(systemName: "chevron.right").font(.caption.weight(.semibold)).foregroundStyle(.tertiary) } }
                }
                .foregroundStyle(.primary)
            }
            if let footer { Text(footer).font(.footnote).foregroundStyle(.secondary) }
        }
    }

    @ViewBuilder private func destination<L: View>(_ title: String, @ViewBuilder label: () -> L) -> some View {
        Button { c.configure = machine.id } label: {
            HStack { label(); Image(systemName: "chevron.right").font(.caption.weight(.semibold)).foregroundStyle(.tertiary) }
        }
        .foregroundStyle(.primary)
        .disabled(locked && title == "Disk")
    }

    // MARK: Bottom bar

    @ViewBuilder private var bottom: some View {
        switch state.control {
        case .start: Button("Start") { c.start(machine) }.tuxProminent()
        case .show: Button("Show") { c.show(machine) }.tuxProminent()
        case .unlock: Button("Unlock") { c.show(machine) }.tuxProminent()
        case .remove: Button("Remove…", role: .destructive) { c.prompt = .remove(machine.id) }
        case .cancel: Button("Cancel") { c.cancelWait(machine.id) }
        case .cancelInstallation: Button("Cancel Installation", role: .destructive) { c.prompt = .cancelInstall(machine.id) }
        case .resume: Button("Resume") { c.perform(.resume, on: machine) }.tuxProminent()
        default: EmptyView()
        }
        if state.canShutDown {
            Spacer()
            Button("Shut Down") { c.prompt = .shutDown(machine.id) }
        }
        if state.control == .forceStop {
            Button("Force Stop", role: .destructive) { c.prompt = .forceStop(machine.id) }
        }
    }
}
