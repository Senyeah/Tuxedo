// SPDX-License-Identifier: GPL-2.0-or-later
import SwiftUI

/// One machine: its values, Start, and the way to Configuration (2-control-centre 3.8).
struct MachinePage: View {
    let id: UUID
    @ObservedObject private var c = MachinesController.shared
    @ObservedObject private var machines = Machines.shared
    @AppStorage("tux.cpus") private var globalCpus = 4

    var body: some View {
        if let m = c.machine(id) {
            let state = pageState(m)
            MachinePageBody(machine: m, state: state, display: c.display(m, state: state), cpus: m.cpuCount(fallback: globalCpus))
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
    @Environment(\.horizontalSizeClass) private var sizeClass
    @Environment(\.dynamicTypeSize) private var type
    @State private var width: CGFloat = 0

    private var regular: Bool { sizeClass == .regular }
    private var wide: Bool { width >= 700 }
    private var locked: Bool { ConfigPolicy.availability(.memory, c.lockContext(machine, state: state)) == .locked }
    private var picture: UIImage? {
        guard c.pictureAllowed(machine), state != .diskMissing else { return nil }
        return ThumbnailCache.shared.image(at: MachinePreview.file(for: machine))
    }

    var body: some View {
        Form {
            header
            issueBox
            if state.isInstall { installSection } else { summary }
            if !state.isInstall, state != .diskMissing { configureSection }
        }
        .frame(maxWidth: 720) // a readable width on a wide detail column
        .frame(maxWidth: .infinity)
        .background(GeometryReader { g in Color.clear.onAppear { width = g.size.width }.onChange(of: g.size.width) { _, w in width = w } })
        .navigationTitle(machine.name)
        .navigationBarTitleDisplayMode(.inline)
        .toolbar { ToolbarItem(placement: .topBarTrailing) { Menu { MachineMenu(machine: machine, state: state) } label: { Label("More", systemImage: "ellipsis") } } }
        .safeAreaInset(edge: .bottom) {
            if !regular { actions.padding(.horizontal, 16).padding(.vertical, 8).background(.bar, ignoresSafeAreaEdges: .bottom) } // rows scroll under a bar, not under bare buttons
        }
    }

    // MARK: Header

    @ViewBuilder private var header: some View {
        Section {
            if let picture {
                Image(uiImage: picture).resizable().aspectRatio(contentMode: .fill)
                    .aspectRatio(16.0 / 10.0, contentMode: .fit)
                    .clipShape(RoundedRectangle(cornerRadius: 20, style: .continuous))
                    .listRowInsets(EdgeInsets()).listRowBackground(Color.clear)
                    .accessibilityLabel(machine.lastUsed.map { "Last picture of \(machine.name), taken " + $0.formatted(date: .numeric, time: .omitted) } ?? "Last picture")
            }
            HStack(spacing: 12) {
                if picture == nil {
                    MachinePicture(machine: machine, allowed: false, glyphSize: 24).frame(width: 56, height: 56)
                        .clipShape(RoundedRectangle(cornerRadius: 12, style: .continuous))
                }
                VStack(alignment: .leading, spacing: 4) {
                    HStack(spacing: 6) {
                        if display.spinner { ProgressView().controlSize(.small) }
                        else if let symbol = display.symbol { Image(systemName: symbol).foregroundStyle(display.color) }
                        Text(display.text).foregroundStyle(display.tone == .warn ? Color.primary : Color.secondary)
                    }
                    if let progress = display.progress { ProgressView(value: progress) }
                }
            }
            if regular { actions }
        }
    }

    @ViewBuilder private var issueBox: some View {
        if let issue = machine.issue, issue.showing, !state.isInstall {
            Section {
                // The header already says it when the row state is the same words.
                if MachineText.reason(issue.reason, detail: issue.detail) != display.text {
                    Label { Text(MachineText.reason(issue.reason, detail: issue.detail)) } icon: { Image(systemName: "exclamationmark.triangle.fill").foregroundStyle(.orange) }
                }
                if let fix = issue.fix { Button(MachineText.fixLabel(fix)) { c.perform(.fix(fix), on: machine) } }
                if issue.dismissable { Button("Dismiss") { Machines.shared.dismissIssue(of: machine.id) } }
            }
        }
    }

    @ViewBuilder private var installSection: some View {
        Section { Button("Show Progress") { c.installing = machine.id } }
    }

    // MARK: Summary

    private struct Cell: Identifiable {
        var id: String { title }
        var title: String
        var value: String
        var footer: String?
        var lockable = false
    }

    private var cells: [Cell] {
        var out = [Cell(title: "System", value: machine.osName ?? "Linux"), Cell(title: "Account", value: machine.user)]
        out.append(Cell(title: "Memory", value: MemoryAmount.text(machine.ramMB) + " GB", footer: memoryPlan, lockable: true))
        out.append(Cell(title: "Processors", value: "\(cpus)", lockable: true))
        if state != .diskMissing {
            let used = machine.bytesUsed
            out.append(Cell(title: "Disk", value: used < 1 << 20 ? "Not used yet" : MachineSize.used(used, of: machine.logicalDiskBytes), lockable: true))
            out.append(Cell(title: "Shared Folders", value: "\(machine.folders?.count ?? 0)"))
            out.append(Cell(title: "Tuxedo Additions", value: machine.additionsReport == nil ? "Not installed" : "Installed"))
        }
        return out
    }

    private var memoryPlan: String? {
        let plan = GuestMemory.plan(machine, free: c.free)
        guard Int(plan.ramMB) < machine.ramMB, plan.ramMB >= 1024 else { return nil }
        return "With \(MachineSize.string(c.free)) free, this machine starts with \(MemoryAmount.text(Int(plan.ramMB))) GB"
    }

    @ViewBuilder private var summary: some View {
        let all = cells
        if wide {
            Section {
                Grid(alignment: .leading, horizontalSpacing: 24, verticalSpacing: 12) {
                    ForEach(Array(stride(from: 0, to: all.count, by: 2)), id: \.self) { i in
                        GridRow {
                            cell(all[i])
                            if i + 1 < all.count { cell(all[i + 1]) } else { Color.clear }
                        }
                    }
                }
                .padding(.vertical, 4)
            }
        } else {
            Section {
                ForEach(all) { row($0) }
            }
        }
    }

    private func row(_ cell: Cell) -> some View {
        VStack(alignment: .leading, spacing: 4) {
            if cell.title == "System" || cell.title == "Account" {
                LabeledContent(cell.title, value: cell.value)
            } else if cell.lockable, locked {
                Button { c.say(MachineText.lockedSetting) } label: {
                    LabeledContent(cell.title) { HStack(spacing: 6) { Text(cell.value); Image(systemName: "lock.fill").accessibilityLabel("Locked while the machine runs") } }
                }
                .foregroundStyle(.primary)
            } else {
                NavigationLink { MachineSettingsView(machine: machine) } label: { LabeledContent(cell.title, value: cell.value) }
            }
            if let footer = cell.footer { Text(footer).font(.footnote).foregroundStyle(.secondary) }
        }
    }

    @ViewBuilder private func cell(_ cell: Cell) -> some View {
        let content = VStack(alignment: .leading, spacing: 2) {
            Text(cell.title).font(.footnote).foregroundStyle(.secondary)
            HStack(spacing: 6) {
                Text(cell.value)
                if cell.lockable, locked { Image(systemName: "lock.fill").font(.footnote).accessibilityLabel("Locked while the machine runs") }
            }
            if let footer = cell.footer { Text(footer).font(.footnote).foregroundStyle(.secondary) }
        }
        .frame(maxWidth: .infinity, alignment: .leading)
        if cell.title == "System" || cell.title == "Account" {
            content
        } else if cell.lockable, locked {
            Button { c.say(MachineText.lockedSetting) } label: { content }.buttonStyle(.plain)
        } else {
            NavigationLink { MachineSettingsView(machine: machine) } label: { content }.buttonStyle(.plain)
        }
    }

    @ViewBuilder private var configureSection: some View {
        Section {
            if locked {
                Button("Configure") { c.say(MachineText.lockedSetting) }.foregroundStyle(.secondary)
            } else {
                NavigationLink("Configure") { MachineSettingsView(machine: machine) }
            }
        }
    }

    // MARK: Actions

    @ViewBuilder private var actions: some View {
        let facts = c.accessFacts(machine)
        let stacked = type.isAccessibilitySize
        let layout = stacked ? AnyLayout(VStackLayout(alignment: .leading, spacing: 12)) : AnyLayout(HStackLayout(spacing: 12))
        layout {
            switch state.control {
            case .start: Button("Start") { c.start(machine) }.tuxProminent().keyboardShortcut(.defaultAction)
            case .show: Button("Show") { c.show(machine) }.tuxProminent().keyboardShortcut(.defaultAction)
            case .unlock: Button("Unlock") { c.show(machine) }.tuxProminent().keyboardShortcut(.defaultAction)
            case .remove: Button("Remove…", role: .destructive) { c.present(.remove(machine.id)) }.tuxProminent()
            case .cancel: Button("Cancel") { c.cancelWait(machine.id) }.tuxGlass()
            case .cancelInstallation: Button("Cancel Installation", role: .destructive) { c.present(.cancelInstall(machine.id)) }.tuxGlass()
            case .resume: Button("Resume") { c.perform(.resume, on: machine) }.tuxProminent()
            case .forceStop: Button("Force Stop", role: .destructive) { c.askForceStop(machine) }.tuxGlass()
            default: EmptyView()
            }
            if state.canShutDown, ListAccess.offered(.shutDown, facts) {
                Button("Shut Down") { c.askShutDown(machine) }.tuxGlass()
            }
        }
        .controlSize(.large)
        .buttonBorderShape(.capsule)
        .fixedSize(horizontal: !stacked, vertical: false)
        .frame(maxWidth: regular && !stacked ? nil : .infinity, alignment: .leading)
    }
}

/// The same page over the running picture.
struct MachinePageSheet: View {
    let id: UUID
    @ObservedObject private var owner = SessionOwner.shared

    var body: some View {
        NavigationStack {
            MachinePage(id: id)
                .toolbar { ToolbarItem(placement: .confirmationAction) { Button("Done") { owner.showDetails = false } } }
        }
    }
}
