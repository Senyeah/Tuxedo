// SPDX-License-Identifier: GPL-2.0-or-later
import SwiftUI

/// One row of the list: the machine and, for a fixture in a debug build, the state it is shown in.
struct MachineEntry: Identifiable {
    var machine: VirtualMachine
    var fixed: ListRowState?
    var id: UUID { machine.id }
}

/// The root: the machine list (iPhone: a stack; iPad: sidebar and detail).
struct MachinesScreen: View {
    @ObservedObject private var c = MachinesController.shared
    @ObservedObject private var machines = Machines.shared
    @ObservedObject private var owner = SessionOwner.shared
    @ObservedObject private var readiness = Readiness.shared
    @Environment(\.horizontalSizeClass) private var sizeClass
    @State private var selection: UUID?
    @State private var path: [UUID] = []

    var body: some View {
        Group {
            if sizeClass == .regular { split } else { stack }
        }
        .modifier(MachineDialogs())
        #if DEBUG
        .onAppear { MachinesDebug.apply(c, select: { selection = $0; path = [$0] }) }
        #endif
    }

    // MARK: Entries

    private var entries: [MachineEntry] {
        #if DEBUG
        if let fixtures = MachinesDebug.entries() { return fixtures }
        #endif
        let all = machines.installing + machines.all + machines.missingDisk
        let states = Dictionary(uniqueKeysWithValues: all.map { ($0.id, c.state(of: $0).holdsSession) })
        return all.sorted { a, b in
            let ra = states[a.id] ?? false, rb = states[b.id] ?? false
            if ra != rb { return ra }
            return (a.lastUsed ?? a.added) > (b.lastUsed ?? b.added)
        }.map { MachineEntry(machine: $0) }
    }

    private func state(_ e: MachineEntry) -> ListRowState { e.fixed ?? c.state(of: e.machine) }

    // MARK: Layouts

    private var stack: some View {
        NavigationStack(path: $path) {
            list(selecting: false)
                .navigationDestination(for: UUID.self) { id in MachinePage(id: id) }
        }
    }

    private var split: some View {
        NavigationSplitView {
            list(selecting: true)
        } detail: {
            NavigationStack {
                if let selection { MachinePage(id: selection).id(selection) }
                else if entries.isEmpty { emptyState }
                else { ContentUnavailableView("Select a machine", systemImage: "terminal") }
            }
        }
    }

    // MARK: List

    @ViewBuilder private func list(selecting: Bool) -> some View {
        let shown = entries
        TimelineView(.animation(minimumInterval: 1, paused: owner.phase != .shuttingDown)) { _ in
            Group {
                if selecting {
                    List(selection: $selection) { content(shown, selecting: true) }
                } else {
                    List { content(shown, selecting: false) }
                }
            }
            .listStyle(.insetGrouped)
            .overlay { if shown.isEmpty, machines.notices.items.isEmpty, !selecting { emptyState } }
            .refreshable { c.rescan() }
        }
        .navigationTitle("Machines")
        .toolbar { toolbar }
    }

    @ViewBuilder private func content(_ shown: [MachineEntry], selecting: Bool) -> some View {
        MachineBanners()
        ForEach(shown) { entry in
            let state = state(entry)
            let display = c.display(entry.machine, state: state)
            Group {
                if selecting {
                    MachineRow(machine: entry.machine, display: display, compactRow: true) { c.perform($0, on: entry.machine) }
                        .tag(entry.id)
                } else {
                    NavigationLink(value: entry.id) {
                        MachineRow(machine: entry.machine, display: display) { c.perform($0, on: entry.machine) }
                    }
                }
            }
            .contextMenu { MachineMenu(machine: entry.machine, state: state) }
            .swipeActions(edge: .trailing) { trailingSwipe(entry.machine, state) }
            .swipeActions(edge: .leading) { leadingSwipe(entry.machine, state, display) }
        }
        if selecting {
            Section {
                Button { c.showSettings = true } label: { Label("Settings", systemImage: "gearshape") }
            }
        }
    }

    @ViewBuilder private func trailingSwipe(_ m: VirtualMachine, _ state: ListRowState) -> some View {
        if MachineMenu.canRemove(state) {
            Button("Remove", role: .destructive) { c.prompt = .remove(m.id) }
        }
        if MachineMenu.canConfigure(state) {
            Button("Configure") { c.configure = m.id }.tint(.gray)
        }
    }

    @ViewBuilder private func leadingSwipe(_ m: VirtualMachine, _ state: ListRowState, _ display: RowDisplay) -> some View {
        if let label = display.controlLabel, [.start, .show, .unlock].contains(display.control) {
            Button(label) { c.perform(display.control, on: m) }.tint(.accentColor)
        }
    }

    @ToolbarContentBuilder private var toolbar: some ToolbarContent {
        if sizeClass != .regular { // the iPad sidebar has its own Settings row
            ToolbarItem(placement: .topBarLeading) {
                Button { c.showSettings = true } label: { Label("Settings", systemImage: "gearshape") }
            }
        }
        ToolbarItem(placement: .topBarTrailing) {
            Menu {
                Button { c.showAddExisting = true } label: { Label("Add Existing Machine…", systemImage: "folder") }
                Button { c.showSettings = true } label: { Label("Storage", systemImage: "internaldrive") }
            } label: { Label("More", systemImage: "ellipsis") }
        }
        if #available(iOS 26, *) { ToolbarSpacer(.fixed, placement: .topBarTrailing) }
        ToolbarItem(placement: .topBarTrailing) {
            Button { c.showInstall = true } label: { Label("New Machine", systemImage: "plus") }
        }
    }

    private var emptyState: some View {
        ContentUnavailableView {
            Label(MachineText.emptyTitle, systemImage: "terminal")
        } description: {
            Text(MachineText.emptyBody)
        } actions: {
            Button("New Machine") { c.showInstall = true }.tuxProminent()
            Button("Add Existing Machine") { c.showAddExisting = true }
        }
    }
}

extension View {
    /// One prominent control for a screen. Glass from iOS 26; the system prominent style before.
    @ViewBuilder func tuxProminent() -> some View {
        if #available(iOS 26, *) { buttonStyle(.glassProminent) } else { buttonStyle(.borderedProminent) }
    }

    @ViewBuilder func tuxGlass() -> some View {
        if #available(iOS 26, *) { buttonStyle(.glass) } else { buttonStyle(.bordered) }
    }
}

/// The menu of 3.5: the same items on a row (long press, right-click) and on the page.
struct MachineMenu: View {
    let machine: VirtualMachine
    let state: ListRowState
    var disableLocked = false
    @ObservedObject private var c = MachinesController.shared

    static func canConfigure(_ s: ListRowState) -> Bool { !s.isInstall && s != .diskMissing && !isBusy(s) }
    static func canRemove(_ s: ListRowState) -> Bool {
        switch s {
        case .off, .diskMissing, .downloadStopped, .readyToStart, .setupStopped, .stoppedUnexpectedly: return true
        default: return false
        }
    }
    private static func isBusy(_ s: ListRowState) -> Bool { if case .busy = s { return true }; return false }

    private var idle: Bool { !state.holdsSession && !state.isInstall && state != .diskMissing }

    var body: some View {
        switch state.control {
        case .start: Button { c.start(machine) } label: { Label("Start", systemImage: "play") }
        case .show: Button { c.show(machine) } label: { Label("Show", systemImage: "macwindow") }
        case .unlock: Button { c.show(machine) } label: { Label("Unlock", systemImage: "lock.open") }
        default: EmptyView()
        }
        if state.canShutDown {
            Button { c.prompt = .shutDown(machine.id) } label: { Label("Shut Down", systemImage: "power") }
        }
        if state.canShutDown || state == .shuttingDown(overdue: false) || state == .shuttingDown(overdue: true) {
            Button(role: .destructive) { c.prompt = .forceStop(machine.id) } label: { Label("Force Stop", systemImage: "stop.circle") }
        }
        if Self.canConfigure(state) {
            Button { c.configure = machine.id } label: { Label("Configure", systemImage: "gearshape") }
        }
        if !state.isInstall {
            Button { c.prompt = .rename(machine.id) } label: { Label("Rename…", systemImage: "pencil") }
        }
        if idle, Machines.shared.refusal(for: machine, .duplicate) == nil {
            Button { c.prompt = .duplicate(machine.id) } label: { Label("Duplicate…", systemImage: "plus.square.on.square") }
            Button { c.prompt = .export(machine.id) } label: { Label("Export…", systemImage: "square.and.arrow.up") }
        }
        if Self.canRemove(state) {
            Button(role: .destructive) { c.prompt = .remove(machine.id) } label: { Label("Remove…", systemImage: "trash") }
        }
    }
}
