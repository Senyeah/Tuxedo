// SPDX-License-Identifier: GPL-2.0-or-later
import SwiftUI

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

    private static var firstRoute: [Route] {
        #if DEBUG
        return SetUpLinuxDebug.route
        #else
        return []
        #endif
    }

    private var snapshot: SetUpLinuxSnapshot {
        #if DEBUG
        if let fixture = SetUpLinuxDebug.fixture { return fixture }
        #endif
        return SetUpLinuxSnapshot.live(readiness: readiness, pairing: pairing)
    }

    var body: some View {
        NavigationStack(path: $path) {
            let page = SetUpLinuxModel.page(machine: snapshot.machine, env: snapshot.env, pairing: snapshot.pairing)
            content(page)
                .navigationTitle("Set Up Linux")
                .navigationBarTitleDisplayMode(.inline)
                .toolbar {
                    ToolbarItem(placement: .cancellationAction) { Button(inAssistant ? "Cancel" : "Not Now") { close() } }
                }
                .navigationDestination(for: Route.self) { route in destination(route) }
        }
        .onAppear {
            jit.refreshPairingStatus()
            pairing.reset()
            readiness.setupOpened()
            TuxLog.log("ui", "Set Up Linux opened")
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
        List {
            Section {
                ForEach(page.intro, id: \.self) { Text($0).foregroundStyle(.secondary) }
            }
            .listRowBackground(Color.clear)
            Section {
                ForEach(page.rows, id: \.step) { row in
                    SetUpLinuxRowView(row: row, index: row.step.rawValue + 1) { perform($0, current: page.current) }
                        .id(row.step)
                }
            }
            // Large text: the buttons scroll with the page, so they never cover a line.
            if type.isAccessibilitySize { Section { bottom(page) }.listRowBackground(Color.clear) }
        }
        .readableWidth()
        .listSectionSpacing(.compact)
        .contentMargins(.top, 0, for: .scrollContent)
        .softBottomEdge()
        // Large text pushes the current step off the screen: bring it back when the step changes.
        .task(id: page.current) {
            guard type.isAccessibilitySize, let current = page.current else { return }
            try? await Task.sleep(nanoseconds: 300_000_000)
            withAnimation { proxy.scrollTo(current, anchor: .top) }
        }
        }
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
    }

    private func symbol(_ mode: SetUpLinuxMode) -> String {
        switch mode {
        case .done: return "checkmark"
        case .otherMethod: return "checkmark"
        default: return "exclamationmark.triangle"
        }
    }

    private func bottom(_ page: SetUpLinuxPage) -> some View {
        VStack(spacing: 8) {
            if let primary = page.primary {
                Button { perform(primary.action, current: page.current) } label: {
                    Text(title(primary)).frame(maxWidth: .infinity, minHeight: 28)
                }
                .tuxProminent().controlSize(.large)
            }
            if let secondary = page.secondary, secondary != page.primary {
                Button(secondary.title) { perform(secondary.action, current: page.current) }
                    .frame(minHeight: 44)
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

    @MainActor static func live(readiness: Readiness, pairing: OnDevicePairing) -> SetUpLinuxSnapshot {
        var code: String?
        if case .pin(let pin) = pairing.phase { code = pin }
        return SetUpLinuxSnapshot(machine: readiness.machine, env: .current,
                                  pairing: SetUpLinuxPairingView(code: code, backgroundLimited: pairing.backgroundLimited))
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

// MARK: Row

/// One step: symbol and state, then its detail while it is the current step.
struct SetUpLinuxRowView: View {
    let row: SetUpLinuxRow
    let index: Int
    let act: (SetUpLinuxAction) -> Void
    @Environment(\.dynamicTypeSize) private var type
    @Environment(\.accessibilityReduceMotion) private var reduceMotion

    var body: some View {
        VStack(alignment: .leading, spacing: 10) {
            header
                .accessibilityElement(children: .combine)
                .accessibilityLabel("Step \(index), \(row.title), \(row.stateWord)")
            if row.isCurrent { detail }
            if !row.buttons.isEmpty && !row.isCurrent { buttons }
        }
        .padding(.vertical, 4)
    }

    @ViewBuilder private var header: some View {
        if type.isAccessibilitySize {
            VStack(alignment: .leading, spacing: 4) {
                HStack(spacing: 10) { symbol; Text(row.title).font(.headline).fixedSize(horizontal: false, vertical: true) }
                Text(row.stateWord).font(.subheadline).foregroundStyle(.secondary)
            }
        } else {
            HStack(spacing: 10) {
                symbol
                Text(row.title).font(.headline).fixedSize(horizontal: false, vertical: true)
                Spacer(minLength: 8)
                Text(row.stateWord).font(.subheadline).foregroundStyle(.secondary)
            }
        }
    }

    @ViewBuilder private var symbol: some View {
        Group {
            switch row.state {
            case .waiting: Image(systemName: "clock").foregroundStyle(.secondary)
            case .working:
                if reduceMotion { Image(systemName: "ellipsis").foregroundStyle(.secondary) } else { ProgressView() }
            case .done: Image(systemName: "checkmark").foregroundStyle(.green)
            case .needsAttention: Image(systemName: "exclamationmark.triangle.fill").foregroundStyle(.orange)
            }
        }
        .font(.body)
        .frame(width: 28, height: 28)
        .accessibilityHidden(true)
    }

    @ViewBuilder private var detail: some View {
        VStack(alignment: .leading, spacing: 6) {
            ForEach(Array(row.detail.enumerated()), id: \.offset) { _, line in
                Text(line).font(.callout).fixedSize(horizontal: false, vertical: true)
            }
            if let code = row.code { codeBlock(code) }
            if let note = row.note {
                Text(note).font(.footnote).foregroundStyle(.secondary).fixedSize(horizontal: false, vertical: true)
            }
        }
        if !row.buttons.isEmpty { buttons }
    }

    private func codeBlock(_ code: String) -> some View {
        Text(code)
            .font(.system(.largeTitle, design: .monospaced).weight(.bold))
            .kerning(type.isAccessibilitySize ? 0 : 6)
            .minimumScaleFactor(0.5)
            .lineLimit(1)
            .textSelection(.enabled)
            .frame(maxWidth: .infinity)
            .padding(.vertical, 8)
            .accessibilityLabel("Pairing code, \(code.map(String.init).joined(separator: ", "))")
    }

    private var buttons: some View {
        VStack(alignment: .leading, spacing: 2) {
            ForEach(Array(row.buttons.enumerated()), id: \.offset) { _, button in
                Button(button.title) { act(button.action) }
                    .buttonStyle(.borderless)
                    .frame(minHeight: 44, alignment: .leading)
            }
        }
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
    /// The list fades out under the bottom buttons instead of running behind them.
    @ViewBuilder func softBottomEdge() -> some View {
        if #available(iOS 26.0, *) { scrollEdgeEffectStyle(.soft, for: .bottom) } else { self }
    }
}

extension View {
    /// Buttons under the content: a bar that keeps its own edge effect on iOS 26, or nothing when the caller puts them in the page.
    @ViewBuilder func bottomBar<Bar: View>(pinned: Bool, @ViewBuilder _ bar: () -> Bar) -> some View {
        if !pinned {
            self
        } else if #available(iOS 26.0, *) {
            safeAreaBar(edge: .bottom, spacing: 0) { bar() }
        } else {
            safeAreaInset(edge: .bottom, spacing: 0) { bar() }
        }
    }
}
