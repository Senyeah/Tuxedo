// SPDX-License-Identifier: GPL-2.0-or-later
import SwiftUI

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

/// What the setup page draws, from a live runner or a saved plan.
struct SetupContent {
    enum Mode: Equatable {
        case running(FirstStartRunner.Stall?)
        case failed(SetupSheet)
        case restart(FirstStartRunner.Finishing, refused: Bool)
        case ready
    }

    var title: String
    var subtitle: String?
    var rows: [FirstStartRunner.Row]
    var log: [String]
    var mode: Mode

    @MainActor static func live(_ runner: FirstStartRunner, restartRefused: Bool) -> SetupContent {
        var c = SetupContent(title: runner.title, subtitle: runner.subtitle, rows: runner.rows, log: runner.detailLines,
                             mode: .running(runner.stall))
        if let sheet = runner.sheet {
            c.title = sheet.headline
            c.subtitle = sheet.summary
            c.mode = .failed(sheet)
        } else if let f = runner.finishing {
            c.title = f.title
            c.subtitle = f.body
            c.mode = f.primary == nil ? .ready : .restart(f, refused: restartRefused)
        }
        return c
    }
}

struct SetupActions {
    var stop: () -> Void = {}
    var showConsole: () -> Void = {}
    var forceStop: () -> Void = {}
    /// The prominent button of a failure: Try Again (or Start), Unlock, Change Account Details.
    var primary: () -> Void = {}
    var changeAccount: () -> Void = {}
    var skip: () -> Void = {}
    var restart: () -> Void = {}
    var later: () -> Void = {}
}

/// One page for the first start and for a setup that stopped. The active step is first; the buttons are under the scroll.
struct SetupPage: View {
    let content: SetupContent
    var actions = SetupActions()
    var tryAgainLabel = FirstStartText.tryAgain
    @State private var logOpen = true
    @State private var fullLog = FirstStartDebug.opens("details")
    @State private var confirmStop = FirstStartDebug.opens("stop")
    @State private var confirmSkip = FirstStartDebug.opens("skip")
    @Environment(\.dynamicTypeSize) private var type

    private var split: (active: FirstStartRunner.Row?, rest: [FirstStartRunner.Row]) { FirstStartRunner.split(content.rows) }

    var body: some View {
        VStack(spacing: 0) {
            ScrollView {
                VStack(alignment: .leading, spacing: 18) {
                    header
                    switch content.mode {
                    case .running: runningCards
                    case .failed(let sheet): failedCards(sheet)
                    case .restart(_, let refused): restartCard(refused)
                    case .ready: EmptyView()
                    }
                    // Large text: the buttons scroll with the page, so they never cover a line.
                    if type.isAccessibilitySize { buttons }
                }
                .padding(16)
                .frame(maxWidth: 600)
                .frame(maxWidth: .infinity)
            }
            if !type.isAccessibilitySize, content.mode != .ready {
                buttons.padding(.horizontal, 16).padding(.vertical, 8).frame(maxWidth: 600).frame(maxWidth: .infinity)
            }
        }
        .background(Color(uiColor: .systemGroupedBackground))
        .alert(FirstStartText.stopTitle, isPresented: $confirmStop) {
            Button(FirstStartText.stopConfirm, role: .destructive, action: actions.stop)
            Button(FirstStartText.keepGoing, role: .cancel) {}
        } message: { Text(FirstStartText.stopMessage) }
        .alert(skip?.title ?? "", isPresented: $confirmSkip) {
            Button(skip?.confirm ?? "", role: .destructive, action: actions.skip)
            Button("Cancel", role: .cancel) {}
        } message: { Text(skip?.message ?? "") }
    }

    private var skip: SetupSheet.Skip? {
        if case .failed(let sheet) = content.mode { return sheet.skip }
        return nil
    }

    private var header: some View {
        VStack(alignment: .leading, spacing: 4) {
            Text(content.title).font(.title.weight(.bold)).accessibilityAddTraits(.isHeader)
            if let subtitle = content.subtitle { Text(subtitle).foregroundStyle(.secondary).monospacedDigit() }
        }
        .fixedSize(horizontal: false, vertical: true)
        .padding(.horizontal, 4)
    }

    private func card<C: View>(@ViewBuilder _ body: () -> C) -> some View {
        VStack(alignment: .leading, spacing: 14) { body() }
            .padding(16)
            .frame(maxWidth: .infinity, alignment: .leading)
            .background(Color(uiColor: .secondarySystemGroupedBackground), in: RoundedRectangle(cornerRadius: 24, style: .continuous))
    }

    // MARK: Cards

    @ViewBuilder private var runningCards: some View {
        let parts = split
        if let row = parts.active {
            card {
                stage(row)
                if let percent = row.percent {
                    ProgressView(value: Double(percent) / 100)
                        .accessibilityLabel(row.title)
                        .accessibilityValue("\(percent) percent")
                }
                if logOpen { LogBox(lines: content.log, height: 110) }
                HStack(spacing: 10) {
                    WideButton(logOpen ? FirstStartText.hideLog : FirstStartText.showLog, kind: .plain) { logOpen.toggle() }
                    copyButton
                }
            }
        }
        rowsCard(parts.rest)
    }

    @ViewBuilder private func failedCards(_ sheet: SetupSheet) -> some View {
        let parts = split
        card {
            if let row = parts.active { stage(row) }
            if let reason = sheet.reason { Text(reason).font(.subheadline) }
            if !content.log.isEmpty {
                LogBox(lines: fullLog ? content.log : Array(content.log.suffix(4)), height: fullLog ? 320 : 90)
                HStack(spacing: 10) {
                    WideButton(fullLog ? FirstStartText.hideLog : FirstStartText.showLog, kind: .plain) { fullLog.toggle() }
                    copyButton
                }
            }
        }
        // Steps that wait for the failed one say so.
        rowsCard(parts.rest.filter { $0.line != nil || $0.reason != nil })
        let notes = [sheet.accountOpenNote, sheet.extra].compactMap { $0 }
        if !notes.isEmpty {
            VStack(alignment: .leading, spacing: 6) { ForEach(notes, id: \.self) { Text($0) } }
                .font(.footnote).foregroundStyle(.secondary).padding(.horizontal, 4)
        }
    }

    @ViewBuilder private func restartCard(_ refused: Bool) -> some View {
        let parts = split
        if let row = parts.active {
            card {
                stage(row)
                if refused {
                    Label { Text(FirstStartText.restartRefused) } icon: { Image(systemName: "exclamationmark.triangle.fill").foregroundStyle(.orange) }
                        .font(.subheadline)
                }
            }
        }
        rowsCard(parts.rest)
    }

    @ViewBuilder private func rowsCard(_ rows: [FirstStartRunner.Row]) -> some View {
        if !rows.isEmpty { card { ForEach(rows) { stage($0) } } }
    }

    private func stage(_ row: FirstStartRunner.Row) -> some View {
        let state: StageRow.State
        switch row.state {
        case .pending: state = .waiting
        case .running: state = .running
        case .done: state = .done
        case .failed, .attention: state = .failed
        }
        let note = [row.line, row.reason].compactMap { $0 }.joined(separator: " ")
        let time = row.seconds.map { row.state == .running ? FirstStartText.clock($0) : FirstStartText.took($0) }
        return StageRow(title: row.title, state: state, note: note.isEmpty ? nil : note, time: time)
    }

    private var copyButton: some View {
        WideButton(FirstStartText.copy, symbol: "doc.on.doc", kind: .plain) { UIPasteboard.general.string = content.log.joined(separator: "\n") }
            .disabled(content.log.isEmpty)
    }

    // MARK: Buttons

    @ViewBuilder private var buttons: some View {
        VStack(spacing: 8) {
            switch content.mode {
            case .running(let stall):
                if stall == .linuxSlow || stall == .linuxNoAnswer || stall == .linuxInstallingTools {
                    WideButton(FirstStartText.showConsole, kind: .plain, action: actions.showConsole)
                }
                if stall == .linuxNoAnswer { WideButton(FirstStartText.forceStop, kind: .destructive, action: actions.forceStop) }
                let layout = type.isAccessibilitySize ? AnyLayout(VStackLayout(alignment: .leading, spacing: 8)) : AnyLayout(HStackLayout(spacing: 12))
                layout {
                    Text(FirstStartText.keepOpen).font(.subheadline).foregroundStyle(.secondary).frame(maxWidth: .infinity, alignment: .leading)
                    Button(FirstStartText.stopConfirm, role: .destructive) { confirmStop = true }
                        .fontWeight(.semibold).buttonStyle(.bordered).tint(.red).buttonBorderShape(.capsule).controlSize(.large)
                }
            case .failed(let sheet):
                WideButton(primaryLabel(sheet), action: actions.primary)
                if sheet.canChangeAccount && sheet.primary != .changeAccount { link(FirstStartText.changeAccount, actions.changeAccount) }
                link(sheet.skip.button) { confirmSkip = true }
            case .restart(let f, _):
                WideButton(f.primary ?? FirstStartText.restartNow, action: actions.restart)
                link(f.secondary ?? FirstStartText.later, actions.later)
            case .ready:
                EmptyView()
            }
        }
    }

    private func primaryLabel(_ sheet: SetupSheet) -> String {
        switch sheet.primary {
        case .tryAgain: return tryAgainLabel
        case .unlock: return FirstStartText.unlock
        case .changeAccount: return FirstStartText.changeAccount
        }
    }

    private func link(_ title: String, _ action: @escaping () -> Void) -> some View {
        Button(action: action) { Text(title).fontWeight(.semibold).frame(maxWidth: .infinity, minHeight: 44) }.buttonStyle(.borderless)
    }
}

struct AccountEdit: Identifiable, Equatable {
    let id = UUID()
    var name: String
    var refused: Set<String>
}

/// The page of the running machine's first start: it follows the runner.
struct LiveSetup: View {
    @ObservedObject var session: FirstStartSession
    var showConsole: () -> Void = {}
    var forceStop: () -> Void = {}
    var restart: () -> Bool = { false }
    @State private var askAccount: AccountEdit?

    var body: some View {
        if let runner = session.runner {
            SetupPage(content: .live(runner, restartRefused: session.restartRefused), actions: actions(runner))
                .sheet(item: $askAccount, onDismiss: { session.setChangingAccount(false) }) { edit in
                    ChangeAccountDetailsSheet(machineName: runner.machineName, userName: edit.name, blocked: edit.refused) { name, password in
                        session.saveAccount(userName: name, password: password)
                    }
                }
        }
    }

    private func actions(_ runner: FirstStartRunner) -> SetupActions {
        let change = {
            _ = Task {
                if await FirstStartAuth.unlock(runner.machineName) {
                    askAccount = AccountEdit(name: runner.plan.userName, refused: refused(runner))
                    session.setChangingAccount(true)
                }
            }
        }
        let primary = runner.sheet?.primary
        return SetupActions(stop: { session.stopSetup() }, showConsole: showConsole, forceStop: forceStop,
                            primary: {
                                if primary == .changeAccount { change() } else if primary == .unlock { session.unlock() } else { session.tryAgain() }
                            },
                            changeAccount: change, skip: { session.skipSteps() },
                            restart: { session.restartNow(perform: restart) }, later: { session.later() })
    }

    /// The name the guest refused is blocked for this edit.
    private func refused(_ runner: FirstStartRunner) -> Set<String> {
        runner.plan.steps.contains { $0.id == FirstStartPlan.accountStep && $0.code == "account_refused" } ? [runner.plan.userName] : []
    }
}

/// The content of the setup sheet over the picture. The host and the DEBUG fake run both show it.
struct FirstStartPanel: View {
    @ObservedObject var session: FirstStartSession
    var showConsole: () -> Void = {}
    var forceStop: () -> Void = {}
    var restart: () -> Bool = { false }

    var body: some View {
        if let runner = session.runner {
            NavigationStack {
                LiveSetup(session: session, showConsole: { session.hidePanel(); showConsole() }, forceStop: forceStop, restart: restart)
                    .navigationBarTitleDisplayMode(.inline)
                    .toolbar {
                        ToolbarItem(placement: .cancellationAction) {
                            Button(runner.panel == .failure ? FirstStartText.close : FirstStartText.hide) { session.hidePanel() }
                        }
                    }
            }
            .presentationDetents([.large])
            .presentationBackgroundInteraction(.disabled)
            .interactiveDismissDisabled()
        }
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
                                restart: { Self.restartGuest(owner) })
            }
            .overlay(alignment: .bottom) { FirstStartReopen(session: session) }
    }

    /// The same shut down and start again as the machine list's: the machine asks Linux to shut down, then starts.
    @MainActor static func restartGuest(_ owner: SessionOwner) -> Bool {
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
