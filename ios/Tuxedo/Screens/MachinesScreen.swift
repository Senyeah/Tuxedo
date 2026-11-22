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
    @Environment(\.horizontalSizeClass) private var sizeClass
    @Environment(\.scenePhase) private var scenePhase

    var body: some View {
        Group {
            if sizeClass == .regular { split } else { stack }
        }
        .modifier(MachineDialogs())
        .safeAreaInset(edge: .bottom) { ToastView() }
        .onAppear { c.refreshFiles() }
        .onChange(of: scenePhase) { _, phase in if phase == .active { c.refreshFiles() } }
        #if DEBUG
        .onAppear { MachinesDebug.apply(c, select: { c.selection = $0 }) }
        #endif
    }

    // MARK: Entries

    private var entries: [MachineEntry] {
        #if DEBUG
        if let fixtures = MachinesDebug.entries() { return fixtures }
        #endif
        let all = machines.installing + machines.all + machines.missingDisk
        return all.sorted { a, b in
            let ra = c.rowStates[a.id]?.holdsSession ?? false, rb = c.rowStates[b.id]?.holdsSession ?? false
            if ra != rb { return ra }
            return (a.lastUsed ?? a.added) > (b.lastUsed ?? b.added)
        }.map { MachineEntry(machine: $0) }
    }

    private func state(_ e: MachineEntry) -> ListRowState { e.fixed ?? c.state(of: e.machine) }

    // MARK: Layouts

    /// The phone's path is derived from the one selection, so a size-class change keeps the open page.
    private var path: Binding<[UUID]> {
        Binding(get: { c.selection.map { [$0] } ?? [] }, set: { c.selection = $0.last })
    }

    private var stack: some View {
        NavigationStack(path: path) {
            list(selecting: false)
                .navigationDestination(for: UUID.self) { id in MachinePage(id: id) }
        }
    }

    private var split: some View {
        NavigationSplitView {
            list(selecting: true)
        } detail: {
            NavigationStack {
                if let selected = c.selection { MachinePage(id: selected).id(selected) }
                else if entries.isEmpty { emptyState }
                else { ContentUnavailableView("Select a machine", systemImage: "terminal") }
            }
        }
    }

    // MARK: List

    @ViewBuilder private func list(selecting: Bool) -> some View {
        let shown = entries
        Group {
            if selecting {
                List(selection: $c.selection) { content(shown, selecting: true) }
            } else {
                List { content(shown, selecting: false) }
            }
        }
        .listStyle(.insetGrouped)
        .overlay { if shown.isEmpty, machines.notices.items.isEmpty, !selecting { emptyState } }
        .refreshable { c.rescan() }
        .navigationTitle("Machines")
        .toolbar { toolbar }
    }

    @ViewBuilder private func content(_ shown: [MachineEntry], selecting: Bool) -> some View {
        MachineBanners()
        ForEach(shown) { entry in
            let state = state(entry)
            let display = c.display(entry.machine, state: state)
            let row = MachineRow(machine: entry.machine, display: display, allowPicture: c.pictureAllowed(entry.machine),
                                 selected: selecting && c.selection == entry.id, sidebar: selecting) {
                c.perform($0, on: entry.machine)
            }
            Group {
                if selecting {
                    row.tag(entry.id)
                } else {
                    // The row itself pushes the page; the hidden link keeps the chevron away from the control.
                    ZStack(alignment: .leading) {
                        NavigationLink(value: entry.id) { EmptyView() }.opacity(0)
                        row
                    }
                }
            }
            .contextMenu { MachineMenu(machine: entry.machine, state: state) }
            .swipeActions(edge: .trailing) { trailingSwipe(entry.machine, state) }
            .swipeActions(edge: .leading) { leadingSwipe(entry.machine, display) }
        }
        if selecting {
            Section {
                Button { c.showSettings = true } label: { Label("Settings", systemImage: "gearshape") }
                    .keyboardShortcut(",")
            }
        }
    }

    @ViewBuilder private func trailingSwipe(_ m: VirtualMachine, _ state: ListRowState) -> some View {
        if MachineMenu.canRemove(state) {
            Button("Remove", role: .destructive) { c.present(.remove(m.id)) }
        }
        if MachineMenu.canConfigure(state) {
            Button("Configure") { c.configure = m.id }.tint(.gray)
        }
    }

    @ViewBuilder private func leadingSwipe(_ m: VirtualMachine, _ display: RowDisplay) -> some View {
        if let label = display.controlLabel, [.start, .show, .unlock].contains(display.control) {
            Button(label) { c.perform(display.control, on: m) }.tint(.accentColor)
        }
    }

    @ToolbarContentBuilder private var toolbar: some ToolbarContent {
        if sizeClass != .regular { // the iPad sidebar has its own Settings row
            ToolbarItem(placement: .topBarLeading) {
                Button { c.showSettings = true } label: { Label("Settings", systemImage: "gearshape") }
                    .keyboardShortcut(",")
            }
        }
        ToolbarItem(placement: .topBarTrailing) {
            Menu {
                Button { c.showAddExisting = true } label: { Label("Add Existing Machine…", systemImage: "folder") }
                Button { c.openStorage() } label: { Label("Storage", systemImage: "internaldrive") }
            } label: { Label("More", systemImage: "ellipsis") }
        }
        if #available(iOS 26, *) { ToolbarSpacer(.fixed, placement: .topBarTrailing) }
        ToolbarItem(placement: .topBarTrailing) {
            Button { c.showInstall = true } label: { Label("New Machine", systemImage: "plus") }
                .keyboardShortcut("n")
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

/// The one transient message of the app, over the root so a pushed page cannot hide it.
struct ToastView: View {
    @ObservedObject private var c = MachinesController.shared

    var body: some View {
        if let toast = c.toast {
            HStack(spacing: 12) {
                Text(toast.text).font(.subheadline).fixedSize(horizontal: false, vertical: true)
                if let url = toast.showFiles {
                    Button("Show in Files") { c.openInFiles(url) }.buttonStyle(.bordered).buttonBorderShape(.capsule).controlSize(.small)
                }
                Button { c.dismissToast() } label: { Image(systemName: "xmark").font(.footnote.weight(.semibold)).frame(minWidth: 32, minHeight: 32) }
                    .buttonStyle(.borderless).accessibilityLabel("Dismiss")
            }
            .padding(.horizontal, 16).padding(.vertical, 10)
            .background(.regularMaterial, in: RoundedRectangle(cornerRadius: 20, style: .continuous))
            .shadow(color: .black.opacity(0.15), radius: 10, y: 2)
            .padding(.horizontal, 16).padding(.bottom, 8)
            .frame(maxWidth: 560)
            .transition(.move(edge: .bottom).combined(with: .opacity))
            .accessibilityElement(children: .contain)
            .onAppear { UIAccessibility.post(notification: .announcement, argument: toast.text) }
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
    @ObservedObject private var c = MachinesController.shared

    static func canConfigure(_ s: ListRowState) -> Bool { !s.isInstall && s != .diskMissing && !s.holdsSession && !isBusy(s) }
    static func canRemove(_ s: ListRowState) -> Bool {
        switch s {
        case .off, .diskMissing, .downloadStopped, .readyToStart, .setupStopped, .stoppedUnexpectedly: return true
        default: return false
        }
    }
    private static func isBusy(_ s: ListRowState) -> Bool { if case .busy = s { return true }; return false }

    private var idle: Bool { !state.holdsSession && !state.isInstall && state != .diskMissing }

    var body: some View {
        let facts = c.accessFacts(machine)
        switch state.control {
        case .start: Button { c.start(machine) } label: { Label("Start", systemImage: "play") }
        case .show: Button { c.show(machine) } label: { Label("Show", systemImage: "macwindow") }
        case .unlock: Button { c.show(machine) } label: { Label("Unlock", systemImage: "lock.open") }
        default: EmptyView()
        }
        if state.canShutDown, ListAccess.offered(.shutDown, facts) {
            Button { c.askShutDown(machine) } label: { Label("Shut Down", systemImage: "power") }
        }
        if state.canShutDown || state == .shuttingDown(overdue: false) || state == .shuttingDown(overdue: true), ListAccess.offered(.forceStop, facts) {
            Button(role: .destructive) { c.askForceStop(machine) } label: { Label("Force Stop", systemImage: "stop.circle") }
        }
        if Self.canConfigure(state) {
            Button { c.configure = machine.id } label: { Label("Configure", systemImage: "gearshape") }
        }
        if !state.isInstall {
            Button { c.present(.rename(machine.id)) } label: { Label("Rename…", systemImage: "pencil") }
        }
        if idle, Machines.shared.refusal(for: machine, .duplicate) == nil {
            Button { c.present(.duplicate(machine.id)) } label: { Label("Duplicate…", systemImage: "plus.square.on.square") }
            Button { c.present(.export(machine.id)) } label: { Label("Export…", systemImage: "square.and.arrow.up") }
        }
        if Self.canRemove(state) {
            Button(role: .destructive) { c.present(.remove(machine.id)) } label: { Label("Remove…", systemImage: "trash") }
        }
    }
}
