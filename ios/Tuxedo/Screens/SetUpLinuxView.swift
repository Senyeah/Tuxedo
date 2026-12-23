// SPDX-License-Identifier: GPL-2.0-or-later
import SwiftUI
import UserNotifications

/// Set Up Linux (design 1-new-machine.v2 3.1): gives Tuxedo permission to run Linux, once. Presented by `WalkthroughSheet`
/// while `JITCoordinator.showSetup` is true. The model decides what shows (`SetUpLinuxModel`); this draws it and runs the
/// actions through `Readiness`, so no JIT work runs on the main thread.
struct SetUpLinuxView: View {
    enum Route: Hashable { case otherWays, pairingFile, stikDebug, trollStore, jailbreak }

    /// Opened by the New Machine assistant: Cancel and Continue instead of Not Now and Done.
    var inAssistant = false

    @ObservedObject private var readiness = Readiness.shared
    @ObservedObject private var pairing = OnDevicePairing.shared
    @ObservedObject private var jit = JITCoordinator.shared
    @State private var path: [Route] = SetUpLinuxView.firstRoute
    @Environment(\.dismiss) private var dismiss
    @Environment(\.dynamicTypeSize) private var type
    @Environment(\.accessibilityReduceMotion) private var reduceMotion
    @Environment(\.scenePhase) private var scenePhase
    @State private var notifies = false

    private static var firstRoute: [Route] {
        #if DEBUG
        return SetUpLinuxDebug.route
        #else
        return []
        #endif
    }

    private var snapshot: SetUpLinuxSnapshot {
        var s: SetUpLinuxSnapshot
        #if DEBUG
        s = SetUpLinuxDebug.fixture ?? .live(readiness: readiness, pairing: pairing)
        #else
        s = .live(readiness: readiness, pairing: pairing)
        #endif
        s.pairing.notifies = s.pairing.notifies || notifies
        return s
    }

    var body: some View {
        NavigationStack(path: $path) {
            let page = SetUpLinuxModel.page(machine: snapshot.machine, env: snapshot.env, pairing: snapshot.pairing)
            content(page)
                .navigationTitle("Allow Linux")
                .navigationBarTitleDisplayMode(.inline)
                .toolbar {
                    ToolbarItem(placement: .cancellationAction) {
                        Button { close() } label: { Label(inAssistant ? "Cancel" : "Not Now", systemImage: "chevron.backward") }
                    }
                }
                .navigationDestination(for: Route.self) { route in destination(route) }
        }
        .onAppear {
            jit.refreshPairingStatus()
            pairing.reset()
            readiness.setupOpened()
            TuxLog.log("ui", "Set Up Linux opened")
        }
        // Asked again when pairing moves or the person returns from Settings.
        .task(id: "\(pairing.phase) \(scenePhase)") {
            let settings = await UNUserNotificationCenter.current().notificationSettings()
            notifies = settings.authorizationStatus == .authorized
        }
        // A sheet swiped away, or one shown from the assistant, must not leave a request to show it again.
        .onDisappear {
            readiness.setupClosed()
            jit.showSetup = false
        }
    }

    // MARK: Page

    @ViewBuilder private func content(_ page: SetUpLinuxPage) -> some View {
        Group {
            switch page.mode {
            case .steps: steps(page)
            case .done, .otherMethod, .notSupported: headline(page)
            }
        }
        .bottomBar(pinned: !type.isAccessibilitySize) { bottom(page) }
    }

    private func steps(_ page: SetUpLinuxPage) -> some View {
        ScrollViewReader { proxy in
            ScrollView {
                VStack(alignment: .leading, spacing: 22) {
                    if let row = page.rows.first(where: \.isCurrent) { current(row, page) }
                    let others = page.rows.filter { !$0.isCurrent }
                    VStack(alignment: .leading, spacing: 16) {
                        ForEach(others, id: \.step) { other($0, page) }
                    }
                    .padding(.horizontal, 4)
                    if let secondary = page.secondary { link(secondary.title) { perform(secondary.action, current: page.current) } }
                    // Large text: the buttons scroll with the page, so they never cover a line.
                    if type.isAccessibilitySize { bottom(page) }
                }
                .padding(16)
                .frame(maxWidth: 560)
                .frame(maxWidth: .infinity)
                .id("top")
            }
            .background(Color(uiColor: .systemGroupedBackground))
            .onChange(of: page.current) { _, _ in withAnimation(reduceMotion ? nil : .default) { proxy.scrollTo("top", anchor: .top) } }
        }
    }

    /// The step to do now: its name, the code if there is one, what to do.
    private func current(_ row: SetUpLinuxRow, _ page: SetUpLinuxPage) -> some View {
        VStack(alignment: .leading, spacing: 14) {
            VStack(spacing: 4) {
                Text(page.stepLine ?? row.title).font(.subheadline.weight(.semibold)).foregroundStyle(.secondary)
                    .accessibilityAddTraits(.isHeader)
                if let code = row.code { codeText(code) }
                TimelineView(.periodic(from: .now, by: 1)) { context in
                    let left = row.state == .working && row.step == .allowPairing
                        ? snapshot.deadline.map { Int($0.timeIntervalSince(context.date).rounded()) } : nil
                    if let note = SetUpLinuxModel.codeNote(secondsLeft: left, hasCode: row.code != nil, notifies: notifies) {
                        Text(note).font(.subheadline).monospacedDigit().foregroundStyle(.secondary).multilineTextAlignment(.center)
                    }
                }
                if row.state == .working, row.code == nil {
                    if reduceMotion { Image(systemName: "ellipsis").foregroundStyle(.secondary).accessibilityLabel("Working") } else { ProgressView().padding(.top, 4) }
                }
            }
            .frame(maxWidth: .infinity)
            if !row.detail.isEmpty || row.note != nil {
                VStack(alignment: .leading, spacing: 6) {
                    ForEach(Array(row.detail.enumerated()), id: \.offset) { _, line in Text(line) }
                    if let note = row.note { Text(note).font(.footnote).foregroundStyle(.secondary) }
                }
                .fixedSize(horizontal: false, vertical: true)
                .frame(maxWidth: .infinity, alignment: .leading)
                .padding(.horizontal, 4)
            }
            if !page.path.isEmpty { settingsPath(page.path) }
            ForEach(Array(row.buttons.enumerated()), id: \.offset) { _, button in link(button.title) { perform(button.action, current: page.current) } }
        }
    }

    private func codeText(_ code: String) -> some View {
        let half = code.count / 2
        return Text(code.count == 6 ? "\(code.prefix(half)) \(code.suffix(half))" : code)
            .font(.largeTitle.weight(.bold)).monospacedDigit()
            .dynamicTypeSize(.accessibility2...)
            .lineLimit(1).minimumScaleFactor(0.4)
            .textSelection(.enabled)
            .accessibilityLabel("Pairing code, \(code.map(String.init).joined(separator: ", "))")
    }

    private func settingsPath(_ path: [String]) -> some View {
        VStack(alignment: .leading, spacing: 8) {
            Text("Enter the code here").font(.subheadline.weight(.semibold)).foregroundStyle(.secondary).padding(.horizontal, 16)
            VStack(alignment: .leading, spacing: 0) {
                ForEach(Array(path.enumerated()), id: \.offset) { i, place in
                    HStack(spacing: 10) {
                        Text("\(i + 1)").font(.subheadline.weight(.bold)).monospacedDigit().foregroundStyle(.secondary).frame(minWidth: 16)
                        Text(place).fontWeight(i == path.count - 1 ? .semibold : .regular).fixedSize(horizontal: false, vertical: true)
                        Spacer(minLength: 0)
                    }
                    .padding(.horizontal, 16).padding(.vertical, 11)
                    .accessibilityElement(children: .combine)
                    if i < path.count - 1 { Divider().padding(.leading, 16) }
                }
            }
            .background(Color(uiColor: .secondarySystemGroupedBackground), in: RoundedRectangle(cornerRadius: 20, style: .continuous))
        }
    }

    private func other(_ row: SetUpLinuxRow, _ page: SetUpLinuxPage) -> some View {
        VStack(alignment: .leading, spacing: 4) {
            StageRow(title: row.title, state: row.state == .done ? .done : .waiting, note: row.hint)
                .accessibilityValue(row.stateWord)
            ForEach(Array(row.buttons.enumerated()), id: \.offset) { _, button in
                Button(button.title) { perform(button.action, current: page.current) }
                    .frame(minHeight: 44).padding(.leading, 36)
            }
        }
    }

    private func link(_ title: String, _ action: @escaping () -> Void) -> some View {
        Button(action: action) { Text(title).fontWeight(.semibold).frame(maxWidth: .infinity, minHeight: 44) }
    }

    private func headline(_ page: SetUpLinuxPage) -> some View {
        let lines = page.headline
        return ScrollView {
            ContentUnavailableView {
                Label(lines.first ?? "", systemImage: symbol(page.mode))
            } description: {
                VStack(spacing: 6) { ForEach(Array(lines.dropFirst()), id: \.self) { Text($0) } }
            }
            .accessibilityElement(children: .combine)
            if type.isAccessibilitySize { bottom(page) }
        }
        .background(Color(uiColor: .systemGroupedBackground))
    }

    private func symbol(_ mode: SetUpLinuxMode) -> String {
        switch mode {
        case .done: return "checkmark"
        case .otherMethod: return "checkmark"
        default: return "exclamationmark.triangle"
        }
    }

    private func bottom(_ page: SetUpLinuxPage) -> some View {
        VStack(spacing: 6) {
            if let primary = page.primary {
                WideButton(title(primary)) { perform(primary.action, current: page.current) }
            }
            if page.mode != .steps, let secondary = page.secondary, secondary != page.primary {
                Button(secondary.title) { perform(secondary.action, current: page.current) }
                    .frame(minHeight: 44)
            }
            if let footnote = page.footnote {
                Text(footnote).font(.footnote).foregroundStyle(.secondary).multilineTextAlignment(.center).fixedSize(horizontal: false, vertical: true)
            }
        }
        .padding(.horizontal, 20).padding(.vertical, 8)
        .frame(maxWidth: 560)
        .frame(maxWidth: .infinity)
    }

    private func title(_ button: SetUpLinuxButton) -> String {
        inAssistant && button.action == .finish ? "Continue" : button.title
    }

    // MARK: Destinations

    @ViewBuilder private func destination(_ route: Route) -> some View {
        switch route {
        case .otherWays: SetUpLinuxOtherWaysView(path: $path)
        case .pairingFile: SetUpLinuxFileView(path: $path)
        case .stikDebug: SetUpLinuxMethodView(kind: .stikDebug, path: $path)
        case .trollStore: SetUpLinuxMethodView(kind: .trollStore, path: $path)
        case .jailbreak: SetUpLinuxMethodView(kind: .jailbreak, path: $path)
        }
    }

    // MARK: Actions

    private func close() {
        jit.showSetup = false
        dismiss()
    }

    private func perform(_ action: SetUpLinuxAction, current: SetupStep?) {
        TuxLog.log("ui", "Set Up Linux: \(action)")
        switch action {
        case .startPairing: readiness.startPairing()
        case .cancelPairing: readiness.cancelPairing()
        case .pairAgain:
            pairing.reset()
            readiness.pairAgain()
        case .openSettings:
            if let url = URL(string: UIApplication.openSettingsURLString) { UIApplication.shared.open(url) }
        case .getLocalDevVPN: UIApplication.shared.open(LocalDevVPN.appStore)
        case .connectLocalDevVPN:
            // Step 3 runs the check with the VPN first; any other step only opens LocalDevVPN.
            if current == .check { readiness.runCheck(connectVPN: true) } else { LocalDevVPN.open() }
        case .openLocalDevVPN: LocalDevVPN.open()
        case .retryCheck(let connectVPN): readiness.runCheck(connectVPN: connectVPN)
        case .retryTest: readiness.retryConnect()
        case .resetSupportFiles: readiness.resetSupport()
        case .otherWays: path.append(.otherWays)
        case .finish, .close: close()
        }
    }
}

/// What the page reads: one copy of the readiness model and the device, taken once for each draw.
struct SetUpLinuxSnapshot {
    var machine: ReadinessMachine
    var env: SetUpLinuxEnvironment
    var pairing: SetUpLinuxPairingView
    /// When a pairing in progress times out.
    var deadline: Date?

    @MainActor static func live(readiness: Readiness, pairing: OnDevicePairing) -> SetUpLinuxSnapshot {
        var code: String?
        if case .pin(let pin) = pairing.phase { code = pin }
        return SetUpLinuxSnapshot(machine: readiness.machine, env: .current,
                                  pairing: SetUpLinuxPairingView(code: code, backgroundLimited: pairing.backgroundLimited),
                                  deadline: pairing.deadlineAt)
    }
}

extension SetUpLinuxEnvironment {
    /// The device as it is now. The helper's kind comes from the same checks `TuxBuiltInJIT.unavailableReason` makes.
    @MainActor static var current: SetUpLinuxEnvironment {
        var env = SetUpLinuxEnvironment()
        env.device = Device.name
        env.chipTooOld = Device.chipTooOld
        env.pairsOnDevice = OnDevicePairing.isSupported
        env.helper = helperState
        return env
    }

    @MainActor private static var helperState: SetUpLinuxHelperState {
        #if targetEnvironment(simulator)
        return .simulator
        #else
        guard #available(iOS 26.0, *) else { return .oldSystem }
        if getenv("LC_HOME_PATH") != nil { return .liveContainer }
        return TuxBuiltInJIT.helperIdentifier == nil ? .missing : .available
        #endif
    }
}

extension View {
    /// A form sheet on the iPad (design 3.1e), the system size elsewhere; the whole page at accessibility sizes.
    func setUpLinuxSheetSize() -> some View { modifier(SetUpLinuxSheetSize()) }
}

private struct SetUpLinuxSheetSize: ViewModifier {
    @Environment(\.dynamicTypeSize) private var type

    @ViewBuilder func body(content: Content) -> some View {
        if #available(iOS 18.0, *) {
            if type.isAccessibilitySize { content.presentationSizing(.page) } else { content.presentationSizing(.form) }
        } else {
            content
        }
    }
}

extension View {
    /// The buttons sit under the list, not over it, so they never cover a row; at accessibility sizes the caller puts them in the list.
    @ViewBuilder func bottomBar<Bar: View>(pinned: Bool, @ViewBuilder _ bar: () -> Bar) -> some View {
        if pinned {
            VStack(spacing: 0) {
                self
                bar().background(Color(uiColor: .systemGroupedBackground))
            }
        } else {
            self
        }
    }
}
