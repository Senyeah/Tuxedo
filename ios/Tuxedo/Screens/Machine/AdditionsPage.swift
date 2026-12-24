// SPDX-License-Identifier: GPL-2.0-or-later
import SwiftUI

/// The versions, the update, the CD and what Linux reported. Never for a machine from before Tuxedo.
struct AdditionsPage: View {
    let id: UUID
    @ObservedObject private var c = MachinesController.shared
    @ObservedObject private var machines = Machines.shared
    @ObservedObject private var owner = SessionOwner.shared
    @ObservedObject private var live = SessionOwner.shared.additions

    var body: some View {
        if let m = c.machine(id) {
            #if DEBUG
            if let fake = AdditionsDebug.shared.page {
                AdditionsPageBody(machine: AdditionsDebug.machine(m), additions: fake, held: true, running: AdditionsDebug.running)
            } else {
                page(m)
            }
            #else
            page(m)
            #endif
        }
    }

    private func page(_ m: VirtualMachine) -> some View {
        let held = owner.core.machine == id
        return AdditionsPageBody(machine: m, additions: live, held: held, running: held && owner.state == 1 && live.running)
    }
}

struct AdditionsPageBody: View {
    let machine: VirtualMachine
    @ObservedObject var additions: TuxAdditions
    /// The session is this machine's.
    var held: Bool
    var running: Bool
    @State private var showUpdate = false
    @State private var confirmRestart = false

    private var liveReport: AdditionsReport? { held ? additions.state.report : nil }
    private var report: AdditionsReport? { liveReport ?? machine.additionsReport }
    /// The update of this machine: its result stays after the machine stopped.
    private var update: AdditionsUpdate? { additions.updateMachine == machine.id ? additions.update : nil }

    private var state: AdditionsPageState {
        AdditionsPageState.of(.init(legacy: machine.guestUser == nil, hasMedia: additions.hasMedia, caps: report?.caps, versions: additions.versions,
                                    update: update, restartNeeded: held && additions.restartNeeded))
    }

    var body: some View {
        let state = state
        List {
            if state == .legacy {
                Section { Text(AdditionsText.legacyGuest).foregroundStyle(.secondary) }
            } else {
                versions(state)
                cd
                if let caps = report?.caps { linux(caps) }
            }
        }
        .listStyle(.insetGrouped)
        .pageColumn()
        .pageTitle(AdditionsText.sectionTitle)
        .safeAreaInset(edge: .bottom) { action(state) }
        .sheet(isPresented: $showUpdate) {
            AdditionsUpdateSheet(additions: additions, typeCommand: { Sharing.paste("\u{15}" + AdditionsPolicy.bootstrapCommand + "\r", console: true) },
                                 restart: { MachinesController.shared.restart(machine) })
        }
        .alert("Restart Linux?", isPresented: $confirmRestart) {
            Button("Restart", role: .destructive) { MachinesController.shared.restart(machine) }
            Button("Cancel", role: .cancel) {}
        } message: { Text("Unsaved work can be lost.") }
        #if DEBUG
        .task { showUpdate = AdditionsDebug.opensSheet }
        #endif
    }

    // MARK: Versions

    private func versions(_ state: AdditionsPageState) -> some View {
        Section {
            LabeledContent("This App", value: additions.versions?.packages["tux-guest"] ?? AdditionsText.noReport)
            LabeledContent("Linux", value: AdditionsPolicy.guestVersion(report?.caps) ?? (report == nil ? AdditionsText.noReport : AdditionsText.notInstalled))
            status(state)
        } header: {
            Text("tux-guest").textCase(nil)
        } footer: {
            VStack(alignment: .leading, spacing: 6) {
                if !additions.hasMedia { Text(AdditionsText.notInThisApp) }
                if report != nil && liveReport == nil { Text("Reported in the last session.") }
                if state.offersUpdate, additions.hasMedia, let why = blocker { Text(why) }
            }
        }
    }

    private var blocker: String? {
        AdditionsPageState.updateBlocker(running: running, hasMedia: additions.hasMedia, jobRunning: additions.state.running)
    }

    @ViewBuilder private func status(_ state: AdditionsPageState) -> some View {
        switch state {
        case .available:
            let changes = AdditionsUpdate.changes(report?.caps, additions.versions)
            mark("arrow.down.circle.fill", .accentColor, "Update available", changes.map(AdditionsUpdate.line).joined(separator: "\n"))
        case .updating:
            StageRow(title: "Updating", state: .running, note: update?.changes.map(AdditionsUpdate.line).joined(separator: "\n"))
        case .failed:
            if let update { StageRow(title: update.title, state: .failed, note: update.failure == .noAgent ? AdditionsText.noAnswer : update.failure.map(AdditionsUpdate.reason)) }
        case .restart:
            mark("arrow.clockwise", .orange, "Restart needed", "Running processes keep the old version")
        case .upToDate:
            StageRow(title: "Up to date", state: .done)
        case .legacy, .noMedia, .noReport:
            EmptyView()
        }
    }

    /// A StageRow with a mark of its own.
    private func mark(_ symbol: String, _ color: Color, _ title: String, _ note: String) -> some View {
        HStack(alignment: .top, spacing: 12) {
            Image(systemName: symbol).foregroundStyle(color).frame(width: 24, height: 24).accessibilityHidden(true)
            VStack(alignment: .leading, spacing: 2) {
                Text(title)
                Text(note).font(.subheadline).foregroundStyle(.secondary)
            }
        }
        .accessibilityElement(children: .combine)
    }

    @ViewBuilder private func action(_ state: AdditionsPageState) -> some View {
        switch state {
        case .updating:
            ActionBar { WideButton("Show Progress", kind: .plain) { showUpdate = true } }
        case .restart:
            ActionBar { WideButton("Restart Linux") { confirmRestart = true } }
        case .available, .noReport, .failed:
            ActionBar {
                WideButton(state == .failed ? "Try Again" : "Update") {
                    additions.startUpdate()
                    showUpdate = true
                }
                .disabled(blocker != nil)
            }
        case .legacy, .noMedia, .upToDate:
            EmptyView()
        }
    }

    // MARK: The CD and the wizard

    private var cd: some View {
        let inserted = held && additions.inserted
        let idle = running && additions.hasMedia && !additions.state.running && update?.active != true
        return Section {
            LabeledContent("CD", value: inserted ? "Inserted" : "Out")
            if inserted {
                Button(AdditionsText.ejectShort) { additions.eject() }.disabled(!idle).accessibilityLabel(AdditionsText.eject)
            } else {
                Button(AdditionsText.insert) { additions.insert() }.disabled(!idle)
            }
            Button("Configure Linux…") {
                additions.closeUpdate()
                AdditionsOpener.wizard(AdditionsWizardRequest(), for: machine)
            }
            .disabled(!idle && !(running && additions.wizardJob?.over == false))
        } footer: {
            VStack(alignment: .leading, spacing: 6) {
                if held, let problem = additions.lastError ?? additions.state.badMedia, update?.failure == nil { Text(problem).foregroundStyle(.red) }
                Text(running ? "Configures the account, the desktop, applications and SSH." : AdditionsText.needsRunning)
            }
        }
    }

    // MARK: Linux

    private func linux(_ caps: AdditionsCaps) -> some View {
        Section {
            LabeledContent("System", value: machine.osName ?? "Linux")
            ForEach(AdditionsPolicy.guestRows(caps, catalogue: additions.catalogue), id: \.label) { LabeledContent($0.label, value: $0.value) }
        } header: {
            Text("Linux").textCase(nil)
        }
    }
}

@MainActor
enum AdditionsOpener {
    /// The wizard shows over the picture: from the list the screen comes back first.
    static func wizard(_ request: AdditionsWizardRequest, for m: VirtualMachine) {
        SessionOwner.shared.openWizard(request)
        if MachinesController.shared.running == nil { MachinesController.shared.show(m) }
    }
}
