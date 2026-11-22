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

/// The checklist of first-start setup (design 3.9): rows, one counter, the time line, Stop Setup.
struct FirstStartChecklist: View {
    let runner: FirstStartRunner
    var stop: () -> Void = {}
    var showConsole: () -> Void = {}
    var forceStop: () -> Void = {}
    @State private var confirmStop = FirstStartDebug.opens("stop")

    var body: some View {
        NavigationStack {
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
                if runner.stall == .linuxSlow || runner.stall == .linuxNoAnswer {
                    Section {
                        if runner.stall == .linuxNoAnswer { Text(FirstStartText.linuxNoTools).foregroundStyle(.secondary) }
                        Button(FirstStartText.showConsole, action: showConsole)
                        if runner.stall == .linuxNoAnswer { Button(FirstStartText.forceStop, role: .destructive, action: forceStop) }
                    }
                }
                if runner.isActive {
                    Section {
                        Button(FirstStartText.stopConfirm, role: .destructive) { confirmStop = true }
                    }
                }
            }
            .navigationTitle(runner.title)
            .navigationBarTitleDisplayMode(.inline)
            .alert(FirstStartText.stopTitle, isPresented: $confirmStop) {
                Button(FirstStartText.stopConfirm, role: .destructive, action: stop)
                Button(FirstStartText.keepGoing, role: .cancel) {}
            } message: { Text(FirstStartText.stopMessage) }
        }
    }
}

/// "Restart “name” to use KDE Plasma?" (3.9c).
struct FirstStartRestartSheet: View {
    let finishing: FirstStartRunner.Finishing
    var restart: () -> Void = {}
    var later: () -> Void = {}

    var body: some View {
        VStack(alignment: .leading, spacing: 16) {
            Text(finishing.title).font(.title3.bold()).fixedSize(horizontal: false, vertical: true)
            if let body = finishing.body { Text(body).foregroundStyle(.secondary).fixedSize(horizontal: false, vertical: true) }
            Spacer(minLength: 0)
            VStack(spacing: 8) {
                Button(action: restart) { Text(finishing.primary ?? "").frame(maxWidth: .infinity) }
                    .tuxProminent().controlSize(.large)
                Button(action: later) { Text(finishing.secondary ?? "").frame(maxWidth: .infinity) }
                    .controlSize(.large)
            }
        }
        .padding(24)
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
    @State private var askAccount: AccountEdit?
    @Environment(\.dynamicTypeSize) private var type

    enum Kind: Equatable { case checklist, failure, restart }

    static func kind(_ runner: FirstStartRunner?) -> Kind? {
        guard let phase = runner?.phase else { return nil }
        switch phase {
        case .attention: return .failure
        case .finished(.restart): return .restart
        case .stopped, .closed: return nil
        default: return .checklist
        }
    }

    private var kind: Kind? { Self.kind(session.runner) }

    var body: some View {
        if let runner = session.runner {
            Group {
                switch kind {
                case .failure:
                    if let data = runner.sheet {
                        SetupNotFinishedSheet(sheet: data, details: runner.detailLines, tryAgain: { session.tryAgain() },
                                              changeAccount: { Task { if await FirstStartAuth.unlock(runner.machineName) { askAccount = AccountEdit(name: runner.plan.userName, refused: refused(runner)) } } },
                                              skip: { session.skipSteps() })
                            .sheet(item: $askAccount) { edit in
                                ChangeAccountDetailsSheet(machineName: runner.machineName, userName: edit.name, blocked: edit.refused) { name, password in
                                    session.saveAccount(userName: name, password: password)
                                }
                            }
                    }
                case .restart:
                    if let f = runner.finishing { FirstStartRestartSheet(finishing: f, restart: { session.restartNow() }, later: { session.later() }) }
                default:
                    FirstStartChecklist(runner: runner, stop: { session.stopSetup() }, showConsole: showConsole, forceStop: forceStop)
                }
            }
            .presentationDetents(kind == .restart ? [.height(type.isAccessibilitySize ? 560 : 300)] : kind == .failure || type.isAccessibilitySize ? [.large] : [.medium, .large])
            .presentationBackgroundInteraction(.disabled)
            .interactiveDismissDisabled()
        }
    }

    /// The name the guest refused is blocked for this edit.
    private func refused(_ runner: FirstStartRunner) -> Set<String> {
        runner.plan.steps.contains { $0.id == FirstStartPlan.accountStep && $0.code == "account_refused" } ? [runner.plan.userName] : []
    }
}

/// The sheet of first-start setup over the session screen.
struct FirstStartHost: ViewModifier {
    @ObservedObject var owner: SessionOwner
    @ObservedObject var session: FirstStartSession

    init(owner: SessionOwner) {
        self.owner = owner
        session = owner.firstStart
    }

    func body(content: Content) -> some View {
        content.sheet(isPresented: Binding(get: { FirstStartPanel.kind(session.runner) != nil }, set: { _ in })) {
            FirstStartPanel(session: session, showConsole: { owner.consoleChoice = .console }, forceStop: { owner.forceStop() })
        }
    }
}
