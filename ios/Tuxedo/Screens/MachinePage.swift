// SPDX-License-Identifier: GPL-2.0-or-later
import SwiftUI

/// One machine: the same page from the list and over the running picture.
struct MachinePage: View {
    let id: UUID
    var context = MachinePageContext.list
    @ObservedObject private var c = MachinesController.shared
    @ObservedObject private var machines = Machines.shared
    @AppStorage("tux.cpus") private var globalCpus = 4

    var body: some View {
        if let m = c.machine(id) {
            let state = pageState(m)
            MachinePageBody(machine: m, state: state, display: c.display(m, state: state), cpus: m.cpuCount(fallback: globalCpus), context: context)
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

/// The same page over the running picture.
struct MachinePageSheet: View {
    let id: UUID
    @Environment(\.dynamicTypeSize) private var type
    @State private var fit: CGFloat = 640
    @State private var span: PageFitKey.Span?
    @State private var pageUp = true
    @State private var detent = PresentationDetent.height(640)

    var body: some View {
        NavigationStack {
            MachinePage(id: id, context: .session)
                .onAppear { pageUp = true }
                .onDisappear { pageUp = false }
        }
        .onPreferenceChange(PageFitKey.self) { span = $0 }
        .task(id: span) { // once it stands still: a page that moves away measures wrong
            guard let span, span.bottom > span.top else { return }
            try? await Task.sleep(nanoseconds: 250_000_000)
            let height = (span.bottom - span.top + 44).rounded()
            guard !Task.isCancelled, pageUp, abs(height - fit) > 1 else { return }
            if detent != .large { detent = .height(height) }
            fit = height
        }
        .presentationDetents(type.isAccessibilitySize ? [.large] : [.height(fit), .large], selection: $detent)
        .presentationDragIndicator(.visible)
    }
}

/// From the top of the page to the foot of the power buttons: the smaller height of the sheet.
struct PageFitKey: PreferenceKey {
    struct Span: Equatable { var top = CGFloat.infinity, bottom = -CGFloat.infinity }
    static var defaultValue: Span?
    static func reduce(value: inout Span?, nextValue: () -> Span?) {
        guard let next = nextValue() else { return }
        var span = value ?? Span()
        span.top = min(span.top, next.top)
        span.bottom = max(span.bottom, next.bottom)
        value = span
    }
}

private extension View {
    func marksPageTop() -> some View { mark { PageFitKey.Span(top: $0.minY) } }
    func marksPageFit() -> some View { mark { PageFitKey.Span(bottom: $0.maxY) } }

    private func mark(_ span: @escaping (CGRect) -> PageFitKey.Span) -> some View {
        background(GeometryReader { g in Color.clear.preference(key: PageFitKey.self, value: span(g.frame(in: .global))) })
    }
}

struct MachinePageBody: View {
    let machine: VirtualMachine
    let state: ListRowState
    let display: RowDisplay
    let cpus: Int
    var context = MachinePageContext.list
    @ObservedObject private var c = MachinesController.shared
    @ObservedObject private var owner = SessionOwner.shared
    @ObservedObject private var link = SessionOwner.shared.screenLink
    @Environment(\.dismiss) private var dismiss
    @Environment(\.dynamicTypeSize) private var type
    @AppStorage(Sharing.PasteKeys.storageKey) private var pasteKeys = Sharing.PasteKeys.control.rawValue
    @State private var confirmRestart = false
    @State private var noPad: String?
    /// A page opened from the menu, where the setup page stands for the rows.
    @State private var route: MachineRoute?
    @State private var debugSheet = false

    private var plan: PagePlan {
        let setupOpen = machine.firstStart?.isOpen == true || (held && owner.firstStart.runner != nil)
        return PagePlan(state: state, installing: machine.install != nil, setupOpen: setupOpen, context: context)
    }
    private var held: Bool { owner.core.machine == machine.id }

    private var vitals: Vitals? {
        if held { return owner.vitals }
        #if DEBUG
        return MachinePageDebug.vitals
        #else
        return nil
        #endif
    }

    private var started: Date? {
        if held { return owner.started }
        #if DEBUG
        return MachinePageDebug.started
        #else
        return nil
        #endif
    }

    var body: some View {
        let plan = plan
        Group {
            switch plan.body {
            case .install: MachineInstallBody(machine: machine)
            case .setup: MachineSetupBody(machine: machine)
            case .none: rows(plan)
            }
        }
        .pageTitle(machine.name)
        .toolbar {
            if plan.body == .none {
                ToolbarItem(placement: .principal) { Text("").accessibilityHidden(true) } // the name stands in the page
            }
            if hasMenu(plan), context == .list || plan.body != .none {
                ToolbarItem(placement: .topBarTrailing) { pageMenu(plan) }
            }
            if context == .session, plan.body != .none {
                ToolbarItem(placement: .cancellationAction) { Button("Close") { close() } }
            }
        }
        .toolbar(context == .session && plan.body == .none ? .hidden : .automatic, for: .navigationBar)
        .navigationDestination(for: MachineRoute.self) { destination($0) }
        .navigationDestination(item: $route) { destination($0) }
        .alert("Restart Linux?", isPresented: $confirmRestart) {
            Button("Restart", role: .destructive) { restart() }
            Button("Cancel", role: .cancel) {}
        } message: { Text("Unsaved work can be lost.") }
        .alert("iPad Screen", isPresented: Binding(get: { noPad != nil }, set: { if !$0 { noPad = nil } })) {
            Button("OK", role: .cancel) {}
        } message: { Text(noPad ?? "") }
        #if DEBUG
        .task { if let debug = MachinePageDebug.takeRoute() { route = debug } }
        .sheet(isPresented: $debugSheet) { MachinePageSheet(id: machine.id).preferredColorScheme(.dark) }
        .task { if context == .list { debugSheet = MachinePageDebug.sheet } }
        #endif
    }

    private func rows(_ plan: PagePlan) -> some View {
        List {
            top(plan)
            issueBox
            if plan.rows {
                if plan.top == .live || !plan.powers.isEmpty {
                    rowSection(PageRows.first)
                    powerSection(plan)
                    rowSection(PageRows.rest)
                } else {
                    rowSection(PageRows.first + PageRows.rest)
                }
            } else {
                powerSection(plan)
            }
            endSection(plan)
        }
        .listStyle(.insetGrouped)
        .listSectionSpacing(14)
        .contentMargins(.top, context == .session ? 16 : 8, for: .scrollContent)
        .pageColumn()
    }

    private func close() {
        owner.showDetails = false
        dismiss()
    }

    // MARK: Top

    @ViewBuilder private func top(_ plan: PagePlan) -> some View {
        Section {
            header(plan).marksPageTop()
            if plan.top == .live {
                figures
                quickControls
            }
            primary(plan)
        }
        .listRowSeparator(.hidden)
        .listRowBackground(Color.clear)
        .listRowInsets(EdgeInsets(top: 4, leading: 2, bottom: 4, trailing: 2))
    }

    private func header(_ plan: PagePlan) -> some View {
        HStack(spacing: 14) {
            if plan.top == .off, !type.isAccessibilitySize {
                MachinePicture(machine: machine, allowed: c.pictureAllowed(machine) && state != .diskMissing, glyphSize: 24)
                    .frame(width: 96, height: 64)
                    .clipShape(RoundedRectangle(cornerRadius: 12, style: .continuous))
            }
            VStack(alignment: .leading, spacing: 2) {
                Button { c.present(.rename(machine.id)) } label: {
                    Text(machine.name).font(.title2.bold()).multilineTextAlignment(.leading)
                        .frame(minHeight: 28, alignment: .leading).contentShape(Rectangle())
                }
                .buttonStyle(.plain)
                .accessibilityHint("Renames the machine")
                subtitle(plan)
                if let progress = display.progress { ProgressView(value: progress) }
            }
            .frame(maxWidth: .infinity, alignment: .leading)
            if context == .session {
                if hasMenu(plan) { pageMenu(plan).modifier(RoundButton()) }
                Button { close() } label: { Image(systemName: "xmark").modifier(RoundButton()) }
                    .buttonStyle(.plain)
                    .accessibilityLabel("Close")
            }
        }
    }

    @ViewBuilder private func subtitle(_ plan: PagePlan) -> some View {
        Group {
            if state == .running, let started {
                TimelineView(.periodic(from: .now, by: 1)) { t in Text("Running for \(SpanText.string(t.date.timeIntervalSince(started)))") }
            } else if plan.top == .off, plan.primary == .start, machine.issue?.showing != true {
                Text(PageText.off(since: machine.lastRun?.ended ?? machine.lastUsed, neverStarted: machine.lastUsed == nil && machine.lastRun == nil,
                                  used: machine.bytesUsed, total: machine.logicalDiskBytes))
            } else {
                HStack(spacing: 6) {
                    if display.spinner { ProgressView().controlSize(.small) }
                    else if let symbol = display.symbol { Image(systemName: symbol).foregroundStyle(display.color).accessibilityHidden(true) }
                    Text(display.text)
                }
            }
        }
        .font(.subheadline)
        .foregroundStyle(.secondary)
        .monospacedDigit()
    }

    private func offersForceStop(_ plan: PagePlan) -> Bool { plan.menuForceStop && ListAccess.offered(.forceStop, c.accessFacts(machine)) }

    private func hasMenu(_ plan: PagePlan) -> Bool { offersForceStop(plan) || plan.body == .setup }

    /// Force Stop; on the setup page also what the rows and the end of the page hold.
    private func pageMenu(_ plan: PagePlan) -> some View {
        Menu {
            if plan.body == .setup {
                ForEach(PageRows.first + PageRows.rest, id: \.self) { r in
                    Button { route = r } label: { Label(PageRows.title(r), systemImage: PageRows.symbol(r)) }
                }
                if held, link.tool != nil { Button(link.toolLabel) { link.toggleTakeBack() } }
                if plan.end.contains(.remove) {
                    Button(role: .destructive) { c.present(.remove(machine.id)) } label: { Label("Remove…", systemImage: "trash") }
                }
            }
            if offersForceStop(plan) {
                Button(role: .destructive) { c.askForceStop(machine) } label: { Label("Force Stop", systemImage: "stop.circle") }
            }
        } label: {
            Label("More", systemImage: "ellipsis").labelStyle(.iconOnly)
        }
    }

    // MARK: Figures and quick controls

    @ViewBuilder private var figures: some View {
        if let v = vitals {
            VStack(spacing: 12) {
                CoreBars(loads: v.cores)
                let layout = type.isAccessibilitySize ? AnyLayout(VStackLayout(alignment: .leading, spacing: 10)) : AnyLayout(HStackLayout(alignment: .top, spacing: 10))
                layout {
                    figure("Memory", PageRows.memory(v.usedMB), v.limitMB.map { "of \(PageRows.memory($0))" })
                    figure("Temperature", HeatText.short(v.heat), HeatText.note(v.heat))
                    figure("Network", "\(v.packetsInPerSecond)", "packets/s in")
                }
            }
            .padding(14)
            .background(Color(.secondarySystemGroupedBackground), in: RoundedRectangle(cornerRadius: 20, style: .continuous))
        }
    }

    private func figure(_ title: String, _ value: String, _ note: String?) -> some View {
        VStack(alignment: .leading, spacing: 1) {
            Text(title).font(.footnote.weight(.semibold)).foregroundStyle(.secondary)
            Text(value).font(.title3.bold()).monospacedDigit().lineLimit(1).minimumScaleFactor(0.6)
            if let note { Text(note).font(.caption).foregroundStyle(.secondary) }
        }
        .frame(maxWidth: .infinity, alignment: .leading)
        .accessibilityElement(children: .combine)
    }

    private var quickControls: some View {
        let columns = Array(repeating: GridItem(.flexible(), spacing: 8), count: type.isAccessibilitySize ? 2 : 4)
        let full = machine.fullScreen == true
        let zoomed = owner.zoom > 1
        return LazyVGrid(columns: columns, spacing: 8) {
            pasteTile
            QuickTile(title: "Zoom", value: PageText.zoom(owner.zoom), symbol: "plus.magnifyingglass", on: zoomed) {
                owner.zoom = PageText.nextZoom(owner.zoom, in: SessionGeometry.zoomLevels)
            }
            .disabled(owner.consoleShown || owner.display.isExternal)
            QuickTile(title: "Full Screen", value: full ? "On" : "Off", symbol: "viewfinder", on: full) {
                PageEdit.machine(machine.id) { $0.fullScreen = full ? nil : true }
            }
            QuickTile(title: "iPad", value: padOn ? "On" : "Off", symbol: "ipad.landscape", on: padOn) { padTapped() }
                .accessibilityHint(link.tool != nil ? link.toolLabel : "")
        }
        .buttonStyle(.plain)
    }

    private var padOn: Bool { link.tool == .takeBack || (link.tool == nil && link.screenName != nil) }

    /// Show the picture on the iPad, take it back, or say why neither works.
    private func padTapped() {
        if link.tool != nil { link.toggleTakeBack() }
        else if let name = link.screenName { noPad = "Showing on \(name)." }
        else {
            noPad = ScreenPeers.shared.pairedCount(override: .current) == 0
                ? "No iPad is paired. Pair one in Settings, under iPad screens."
                : "Open Tuxedo Screen on a paired iPad to show this machine there."
        }
    }

    /// The system's paste button: iOS asks no permission for it.
    private var pasteTile: some View {
        VStack(spacing: 2) {
            PasteButton(payloadType: String.self) { texts in
                guard let text = texts.first else { return }
                Task { @MainActor in
                    Sharing.paste(text, console: owner.consoleShown, keys: Sharing.PasteKeys(rawValue: pasteKeys) ?? .control)
                    closePage()
                }
            }
            .labelStyle(.titleAndIcon)
            .tint(.accentColor)
            .buttonBorderShape(.capsule)
            .controlSize(.small)
            .dynamicTypeSize(...DynamicTypeSize.accessibility1)
            if !owner.consoleShown {
                Menu {
                    Picker("Paste With", selection: $pasteKeys) {
                        Text("Ctrl+V").tag(Sharing.PasteKeys.control.rawValue)
                        Text("Ctrl+Shift+V (terminals)").tag(Sharing.PasteKeys.controlShift.rawValue)
                    }
                } label: {
                    HStack(spacing: 3) {
                        Text(PageText.pasteKeys(pasteKeys))
                        Image(systemName: "chevron.up.chevron.down").imageScale(.small)
                    }
                    .font(.caption).foregroundStyle(.secondary).lineLimit(1).minimumScaleFactor(0.6)
                    .frame(maxWidth: .infinity, minHeight: 30).contentShape(Rectangle())
                }
                .accessibilityLabel("Paste With")
                .accessibilityValue(PageText.pasteKeys(pasteKeys))
            }
        }
        .padding(.horizontal, 2)
        .frame(maxWidth: .infinity, minHeight: 86, maxHeight: .infinity)
        .background(Color(.secondarySystemGroupedBackground), in: RoundedRectangle(cornerRadius: 20, style: .continuous))
    }

    private func closePage() {
        if context == .session { owner.showDetails = false } else { c.show(machine) }
    }

    @ViewBuilder private func primary(_ plan: PagePlan) -> some View {
        switch plan.primary {
        case .none: EmptyView()
        case .start: WideButton("Start", symbol: "bolt") { c.start(machine) }.keyboardShortcut(.defaultAction)
        case .show: WideButton("Show", symbol: "macwindow") { c.show(machine) }.keyboardShortcut(.defaultAction)
        case .unlock: WideButton("Unlock", symbol: "lock.open") { c.show(machine) }.keyboardShortcut(.defaultAction)
        case .cancel: WideButton("Cancel", kind: .plain) { c.cancelWait(machine.id) }
        case .remove: WideButton("Remove…", kind: .destructive) { c.present(.remove(machine.id)) }
        }
    }

    // MARK: Problem

    @ViewBuilder private var issueBox: some View {
        if let issue = machine.issue, issue.showing {
            Section {
                Label { Text(MachineText.reason(issue.reason, detail: issue.detail)) } icon: {
                    Image(systemName: "exclamationmark.triangle.fill").foregroundStyle(.orange)
                }
                if let fix = issue.fix, fix != .start { Button(MachineText.fixLabel(fix)) { c.perform(.fix(fix), on: machine) } }
                if issue.dismissable { Button("Dismiss") { Machines.shared.dismissIssue(of: machine.id) } }
            }
        }
    }

    // MARK: Rows

    private func rowSection(_ routes: [MachineRoute]) -> some View {
        Section {
            ForEach(routes, id: \.self) { route in
                NavigationLink { destination(route) } label: {
                    PageRow(title: PageRows.title(route), symbol: PageRows.symbol(route), value: value(route))
                }
            }
        }
    }

    private func value(_ route: MachineRoute) -> String {
        switch route {
        case .hardware: return PageRows.hardware(cpus: cpus, ramMB: machine.ramMB)
        case .folders: return PageRows.folders(machine.folders?.count ?? 0)
        case .network: return PageRows.network(machine.forwards ?? [])
        case .screen: return PageRows.screen(touch: machine.usesTouch)
        case .protection: return "Face ID"
        case .additions:
            let live = held ? owner.additions.state.caps : nil
            return PageRows.additions(caps: live ?? machine.additionsReport?.caps, versions: owner.additions.versions,
                                      legacy: machine.guestUser == nil, restart: held && owner.additions.restartNeeded)
        }
    }

    private func destination(_ route: MachineRoute) -> some View { MachineRoutePage(route: route, id: machine.id) }

    // MARK: Power and the end

    @ViewBuilder private func powerSection(_ plan: PagePlan) -> some View {
        if !plan.powers.isEmpty {
            let facts = c.accessFacts(machine)
            let layout = type.isAccessibilitySize ? AnyLayout(VStackLayout(spacing: 10)) : AnyLayout(HStackLayout(spacing: 10))
            Section {
                layout {
                    ForEach(plan.powers, id: \.self) { power in
                        switch power {
                        case .shutDown:
                            WideButton("Shut Down", symbol: "power", kind: .destructive) { c.askShutDown(machine) }
                                .disabled(!ListAccess.offered(.shutDown, facts))
                        case .restart:
                            WideButton("Restart", kind: .plain) { confirmRestart = true }
                        case .forceStop:
                            WideButton("Force Stop", kind: .destructive) { c.askForceStop(machine) }
                        }
                    }
                }
                .marksPageFit()
            }
            .listRowBackground(Color.clear)
            .listRowInsets(EdgeInsets())
        }
    }

    private func restart() { c.restart(machine) }

    @ViewBuilder private func endSection(_ plan: PagePlan) -> some View {
        let shown = plan.end.filter { $0 == .remove || Machines.shared.refusal(for: machine, $0 == .export ? .export : .duplicate) == nil }
        if !shown.isEmpty {
            Section {
                ForEach(shown, id: \.self) { end in
                    switch end {
                    case .duplicate: Button("Duplicate") { c.present(.duplicate(machine.id)) }
                    case .export: Button("Export") { c.present(.export(machine.id)) }
                    case .remove: Button("Remove", role: .destructive) { c.present(.remove(machine.id)) }
                    }
                }
            }
            ExportProgress(id: machine.id)
        }
    }
}

/// An export of this machine, and the finished folder to move out of Tuxedo.
private struct ExportProgress: View {
    let id: UUID
    @ObservedObject private var machines = Machines.shared
    @State private var moving = false

    var body: some View {
        if machines.exportID != id { EmptyView() }
        else if machines.exporting != nil {
            Section { ProgressView(value: machines.exported) { Text("Exporting. Keep Tuxedo open.").font(.footnote) } }
        } else if let folder = machines.lastExport {
            Section {
                Button("Move Out of Tuxedo…") { moving = true }
                    .fileMover(isPresented: $moving, file: folder) { result in
                        switch result {
                        case .success: machines.lastExport = nil
                        case .failure(let error): machines.lastError = error.localizedDescription
                        }
                    }
            } footer: {
                Text("Saved in Files, under Tuxedo, Exports. Deleting Tuxedo deletes it too.")
            }
        }
    }
}

struct PageRow: View {
    var title: String
    var symbol: String
    var value: String
    @Environment(\.dynamicTypeSize) private var type

    var body: some View {
        HStack(spacing: 12) {
            Image(systemName: symbol).foregroundStyle(.tint).frame(minWidth: 24).accessibilityHidden(true)
            if type.isAccessibilitySize {
                VStack(alignment: .leading, spacing: 2) { Text(title); Text(value).foregroundStyle(.secondary) }
            } else {
                Text(title).lineLimit(1).layoutPriority(1)
                Spacer(minLength: 8)
                Text(value).foregroundStyle(.secondary).lineLimit(1).minimumScaleFactor(0.8)
            }
        }
        .frame(minHeight: 28)
        .accessibilityElement(children: .combine)
    }
}

private struct RoundButton: ViewModifier {
    func body(content: Content) -> some View {
        content.font(.body.weight(.semibold)).foregroundStyle(.primary)
            .frame(width: 44, height: 44)
            .background(Color(.secondarySystemGroupedBackground), in: Circle())
            .contentShape(Circle())
            .dynamicTypeSize(...DynamicTypeSize.accessibility1)
    }
}

private struct QuickTile: View {
    var title: String
    var value: String
    var symbol: String
    var on = false
    var action: () -> Void
    @Environment(\.isEnabled) private var enabled

    var body: some View {
        Button(action: action) {
            VStack(spacing: 4) {
                Image(systemName: symbol).font(.title3)
                Text(title).font(.footnote.weight(.semibold)).lineLimit(1).minimumScaleFactor(0.6)
                Text(value).font(.caption).foregroundStyle(on ? AnyShapeStyle(.white.opacity(0.85)) : AnyShapeStyle(.secondary))
            }
            .foregroundStyle(on ? .white : .primary)
            .padding(.horizontal, 2)
            .frame(maxWidth: .infinity, minHeight: 86, maxHeight: .infinity)
            .background(on ? AnyShapeStyle(.tint) : AnyShapeStyle(Color(.secondarySystemGroupedBackground)),
                        in: RoundedRectangle(cornerRadius: 20, style: .continuous))
            .contentShape(Rectangle())
        }
        .opacity(enabled ? 1 : 0.4)
        .accessibilityLabel(title)
        .accessibilityValue(value)
    }
}
