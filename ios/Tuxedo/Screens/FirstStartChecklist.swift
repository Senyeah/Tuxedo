// SPDX-License-Identifier: GPL-2.0-or-later
import SwiftUI

/// One row of a setup checklist: a state symbol, the title, and a second line.
struct FirstStartRowView: View {
    let row: FirstStartRunner.Row
    @ScaledMetric(relativeTo: .body) private var markerSize: CGFloat = 24

    private var stateWord: String {
        switch row.state {
        case .pending: return "Waiting"
        case .running: return "Running"
        case .done: return "Done"
        case .failed: return "Failed"
        case .attention: return "Needs attention"
        }
    }

    var body: some View {
        HStack(alignment: .top, spacing: 12) {
            marker.frame(width: markerSize, height: markerSize)
            VStack(alignment: .leading, spacing: 2) {
                Text(row.title).font(.body)
                if let line = row.line { Text(line).font(.footnote).foregroundStyle(.secondary) }
                if let reason = row.reason { Text(reason).font(.footnote).foregroundStyle(.primary) }
            }
            Spacer(minLength: 0)
        }
        .accessibilityElement(children: .combine)
        .accessibilityValue(stateWord)
    }

    @ViewBuilder private var marker: some View {
        switch row.state {
        case .pending: Image(systemName: "circle").foregroundStyle(.tertiary)
        case .running: ProgressView().controlSize(.small)
        case .done: Image(systemName: "checkmark.circle.fill").foregroundStyle(.green)
        case .failed, .attention: Image(systemName: "exclamationmark.triangle.fill").foregroundStyle(.orange)
        }
    }
}

/// The controls under a sheet's list: laid out below it, so the list scrolls clear and nothing sits under the bar.
struct FirstStartBar<Content: View>: View {
    @ViewBuilder var content: Content

    var body: some View {
        VStack(spacing: 8) { content }
            .controlSize(.large)
            .dynamicTypeSize(...DynamicTypeSize.accessibility1)
            .padding(.horizontal, 16)
            .padding(.vertical, 8)
            .frame(maxWidth: .infinity)
            .background(.bar)
    }
}

/// The output of the job behind "Show Details": a pane of a fixed height that stays on the newest line.
struct FirstStartDetails: View {
    let lines: [String]
    @Binding var open: Bool

    var body: some View {
        DisclosureGroup(open ? FirstStartText.hideDetails : FirstStartText.showDetails, isExpanded: $open) {
            ScrollView {
                Text(lines.isEmpty ? FirstStartText.noDetails : lines.joined(separator: "\n"))
                    .font(.system(.caption2, design: .monospaced))
                    .frame(maxWidth: .infinity, alignment: .leading)
                    .textSelection(.enabled)
            }
            .defaultScrollAnchor(.bottom)
            .frame(height: 220)
            if !lines.isEmpty {
                Button(FirstStartText.copy) { UIPasteboard.general.string = lines.joined(separator: "\n") }
            }
        }
    }
}

/// The checklist of first-start setup: rows, one counter, the time line, Stop Setup.
struct FirstStartChecklist: View {
    let runner: FirstStartRunner
    var stop: () -> Void = {}
    var hide: () -> Void = {}
    var showConsole: () -> Void = {}
    var forceStop: () -> Void = {}
    @State private var confirmStop = FirstStartDebug.opens("stop")
    @State private var showDetails = FirstStartDebug.opens("details")

    private var stalled: Bool { runner.stall == .linuxSlow || runner.stall == .linuxNoAnswer || runner.stall == .linuxInstallingTools }

    var body: some View {
        NavigationStack {
            VStack(spacing: 0) {
                List {
                    Section {
                        ForEach(runner.rows) { FirstStartRowView(row: $0) }
                    } header: {
                        Text(runner.finishing?.title ?? runner.counter).font(.headline).foregroundStyle(.primary).textCase(nil)
                    } footer: {
                        VStack(alignment: .leading, spacing: 4) {
                            if let time = runner.timeLine { Text(time) }
                            if runner.isActive { Text(FirstStartText.keepOpen) }
                        }
                    }
                    Section { FirstStartDetails(lines: runner.detailLines, open: $showDetails) }
                }
                if runner.isActive {
                    FirstStartBar {
                        if stalled { Button(FirstStartText.showConsole, action: showConsole).tuxGlass() }
                        if runner.stall == .linuxNoAnswer { Button(FirstStartText.forceStop, role: .destructive, action: forceStop).tuxGlass().foregroundStyle(.red) }
                        Button(FirstStartText.stopConfirm, role: .destructive) { confirmStop = true }.tuxGlass().foregroundStyle(.red)
                    }
                }
            }
            .navigationTitle(runner.title)
            .navigationBarTitleDisplayMode(.inline)
            .toolbar { ToolbarItem(placement: .cancellationAction) { Button(FirstStartText.hide, action: hide) } }
            .alert(FirstStartText.stopTitle, isPresented: $confirmStop) {
                Button(FirstStartText.stopConfirm, role: .destructive, action: stop)
                Button(FirstStartText.keepGoing, role: .cancel) {}
            } message: { Text(FirstStartText.stopMessage) }
        }
    }
}

/// "Restart “name” to use KDE Plasma?" It scrolls at the large text sizes, so no button is cut off.
struct FirstStartRestartSheet: View {
    let finishing: FirstStartRunner.Finishing
    var refused = false
    var restart: () -> Void = {}
    var later: () -> Void = {}

    var body: some View {
        VStack(spacing: 0) {
            ScrollView {
                VStack(alignment: .leading, spacing: 12) {
                    Text(finishing.title).font(.title3.bold()).fixedSize(horizontal: false, vertical: true)
                    if let body = finishing.body { Text(body).foregroundStyle(.secondary).fixedSize(horizontal: false, vertical: true) }
                    if refused {
                        Label { Text(FirstStartText.restartRefused).foregroundStyle(.primary) } icon: { Image(systemName: "exclamationmark.triangle.fill").foregroundStyle(.orange) }
                            .font(.footnote)
                    }
                }
                .frame(maxWidth: .infinity, alignment: .leading)
                .padding(24)
            }
            FirstStartBar {
                Button(action: restart) { Text(finishing.primary ?? "").frame(maxWidth: .infinity) }.tuxProminent()
                Button(action: later) { Text(finishing.secondary ?? "").frame(maxWidth: .infinity) }.buttonStyle(.bordered).buttonBorderShape(.capsule)
            }
        }
    }
}

struct AccountEdit: Identifiable, Equatable {
    let id = UUID()
    var name: String
    var refused: Set<String>
}

/// The content of the setup sheet: it follows the runner. The host and the DEBUG fake run both show it.
struct FirstStartPanel: View {
    @ObservedObject var session: FirstStartSession
    var showConsole: () -> Void = {}
    var forceStop: () -> Void = {}
    var restart: () -> Bool = { false }
    @State private var askAccount: AccountEdit?
    @Environment(\.dynamicTypeSize) private var type

    var body: some View {
        if let runner = session.runner {
            Group {
                switch runner.panel {
                case .failure:
                    if let data = runner.sheet {
                        SetupNotFinishedSheet(sheet: data, details: runner.detailLines,
                                              primaryAction: { session.tryAgain() }, unlock: { session.unlock() },
                                              changeAccount: { Task { if await FirstStartAuth.unlock(runner.machineName) { askAccount = AccountEdit(name: runner.plan.userName, refused: refused(runner)); session.setChangingAccount(true) } } },
                                              skip: { session.skipSteps() }, close: { session.hidePanel() })
                            .sheet(item: $askAccount, onDismiss: { session.setChangingAccount(false) }) { edit in
                                ChangeAccountDetailsSheet(machineName: runner.machineName, userName: edit.name, blocked: edit.refused) { name, password in
                                    session.saveAccount(userName: name, password: password)
                                }
                            }
                    }
                case .restart:
                    if let f = runner.finishing {
                        FirstStartRestartSheet(finishing: f, refused: session.restartRefused,
                                               restart: { session.restartNow(perform: restart) }, later: { session.later() })
                    }
                default:
                    FirstStartChecklist(runner: runner, stop: { session.stopSetup() }, hide: { session.hidePanel() },
                                        showConsole: { session.hidePanel(); showConsole() }, forceStop: forceStop)
                }
            }
            .presentationDetents(detents(runner.panel))
            .presentationBackgroundInteraction(.disabled)
            .interactiveDismissDisabled()
        }
    }

    private func detents(_ kind: FirstStartRunner.PanelKind?) -> Set<PresentationDetent> {
        if kind == .failure || type.isAccessibilitySize { return [.large] }
        if kind == .restart { return [.height(340)] }
        return [.medium, .large]
    }

    /// The name the guest refused is blocked for this edit.
    private func refused(_ runner: FirstStartRunner) -> Set<String> {
        runner.plan.steps.contains { $0.id == FirstStartPlan.accountStep && $0.code == "account_refused" } ? [runner.plan.userName] : []
    }
}

/// The sheet of first-start setup over the session screen, and a small control to open it again after Close.
struct FirstStartHost: ViewModifier {
    @ObservedObject var owner: SessionOwner
    @ObservedObject var session: FirstStartSession

    init(owner: SessionOwner) {
        self.owner = owner
        session = owner.firstStart
    }

    func body(content: Content) -> some View {
        content
            .sheet(isPresented: Binding(get: { session.panelShown }, set: { _ in })) {
                FirstStartPanel(session: session, showConsole: { owner.consoleChoice = .console }, forceStop: { owner.forceStop() },
                                restart: { restartGuest() })
            }
            .overlay(alignment: .bottom) { FirstStartReopen(session: session) }
    }

    /// The same shut down and start again as the machine list's: the machine asks Linux to shut down, then starts.
    private func restartGuest() -> Bool {
        guard let id = owner.machine?.id, owner.phase.canAskShutdown else { return false }
        MachinesController.shared.shutDownAndStart(next: id)
        return true
    }
}

/// The small control that opens the setup sheet again after Close or Hide.
struct FirstStartReopen: View {
    @ObservedObject var session: FirstStartSession

    var body: some View {
        if session.canReopen, let runner = session.runner {
            Button { session.showPanel() } label: {
                Text(runner.panel == .failure ? FirstStartText.sheetTitle : runner.counter).padding(.horizontal, 6)
            }
            .tuxGlass()
            .controlSize(.large)
            .padding(.bottom, 12)
        }
    }
}
