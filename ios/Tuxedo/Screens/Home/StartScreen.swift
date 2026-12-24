// SPDX-License-Identifier: GPL-2.0-or-later
import SwiftUI

/// Puts the start screen over the session while a start is under way. A Face ID refusal is the session's to show.
struct StartScreenHost: View {
    @ObservedObject private var start = StartModel.shared
    @ObservedObject private var owner = SessionOwner.shared

    var body: some View {
        ZStack {
            if let progress = start.progress, let machine = start.machine,
               !(owner.gate.phase == .refused && owner.core.machine == machine.id) {
                StartScreen(machine: machine, progress: progress)
                    .transition(.opacity)
            }
        }
    }
}

struct StartScreen: View {
    let machine: VirtualMachine
    let progress: StartProgress
    @ObservedObject private var start = StartModel.shared
    @ObservedObject private var c = MachinesController.shared
    @State private var showLog = false
    @State private var confirmStop = false

    private var failed: Bool { progress.failure != nil }
    private var picture: UIImage? {
        c.pictureAllowed(machine) ? ThumbnailCache.shared.image(at: MachinePreview.file(for: machine)) : nil
    }

    var body: some View {
        GeometryReader { geo in
            ScrollView {
                VStack(spacing: 16) {
                    Text(failed ? "\(machine.name) did not start" : "Starting \(machine.name)")
                        .font(.title.bold()).multilineTextAlignment(.center)
                        .accessibilityAddTraits(.isHeader)
                    stages
                    if progress.waitingForOther { overdue }
                    buttons
                    Button("Show Log") { showLog = true }
                        .fontWeight(.semibold).frame(minHeight: 44)
                }
                .padding(.horizontal, 20).padding(.vertical, 24)
                .frame(maxWidth: 440)
                .frame(maxWidth: .infinity, minHeight: geo.size.height)
            }
            .scrollBounceBehavior(.basedOnSize)
        }
        .background {
            ZStack {
                Color.black
                if let picture { Color.clear.overlay { Image(uiImage: picture).resizable().scaledToFill() }.clipped() }
                Color.black.opacity(failed ? 0.68 : 0.62)
            }
            .ignoresSafeArea()
            .accessibilityHidden(true)
        }
        .environment(\.colorScheme, .dark)
        .accessibilityAddTraits(.isModal)
        .sheet(isPresented: $showLog) { StartLog() }
        .onReceive(SessionOwner.shared.firstStart.objectWillChange) { _ in // its page cannot open behind this sheet
            DispatchQueue.main.async { if SessionOwner.shared.firstStart.panelShown { showLog = false } }
        }
        .confirmationDialog(MachineText.forceStopTitle(machine.name), isPresented: $confirmStop, titleVisibility: .visible) {
            Button("Force Stop", role: .destructive) { c.forceStartStop(machine.id) }
        } message: { Text(MachineText.forceStopMessage) }
        .onChange(of: announcement, initial: true) { _, text in UIAccessibility.post(notification: .announcement, argument: text) }
    }

    private var announcement: String {
        guard let row = progress.rows.first(where: { $0.status == .running || $0.status == .failed }) else { return "" }
        let title = title(row.stage)
        guard row.status == .failed, let failure = progress.failure else { return title }
        return "\(title). \(StartProgress.reason(failure, device: Device.name))"
    }

    private func title(_ stage: StartProgress.Stage) -> String {
        progress.title(stage, system: HomeLogic.systemWord(machine.osName), other: start.other?.name ?? "")
    }

    private var stages: some View {
        TimelineView(.periodic(from: .now, by: 1)) { _ in
            VStack(alignment: .leading, spacing: 18) {
                ForEach(progress.rows, id: \.stage) { row in
                    StageRow(title: title(row.stage), state: state(row.status),
                             note: progress.note(row, usual: start.durations.usual(row.stage), device: Device.name), time: time(row))
                }
            }
            .padding(20)
            .frame(maxWidth: .infinity, alignment: .leading)
            .background(Color(white: 0.11).opacity(0.95), in: RoundedRectangle(cornerRadius: 26, style: .continuous))
        }
    }

    private func state(_ status: StartProgress.Status) -> StageRow.State {
        switch status {
        case .waiting: return .waiting
        case .running: return .running
        case .done: return .done
        case .failed: return .failed
        }
    }

    private func time(_ row: StartProgress.Row) -> String? {
        let seconds: TimeInterval?
        switch row.status {
        case .done: seconds = row.took
        case .running: seconds = row.began.map { StartModel.now - $0 }
        default: seconds = nil
        }
        return seconds.flatMap { $0 >= 1 ? SpanText.string($0.rounded()) : nil }
    }

    /// The machine that must stop first did not answer the power key.
    private var overdue: some View {
        TimelineView(.periodic(from: .now, by: 1)) { context in
            if let other = start.other,
               HomeLogic.overdue(since: c.shutdownSince, keptWaiting: c.keptWaitingAt, now: context.date, wait: SessionMachine.shutdownWait) {
                VStack(spacing: 8) {
                    Text("Linux has not powered off.").font(.headline)
                    HStack(spacing: 10) {
                        WideButton("Force Stop", kind: .destructive) { c.askForceStop(other) }
                        WideButton("Keep Waiting", kind: .plain) { c.keepWaiting() }
                    }
                }
            }
        }
    }

    @ViewBuilder private var buttons: some View {
        if let failure = progress.failure {
            let actions = StartProgress.actions(failure, builtIn: progress.row(.vpn) != nil)
            if let main = actions.first { WideButton(label(main)) { run(main) } }
            AdaptiveRow {
                ForEach(actions.dropFirst(), id: \.self) { action in
                    WideButton(label(action), kind: .plain) { run(action) }
                }
            }
        } else {
            WideButton("Cancel", kind: .plain) { cancel() }
        }
    }

    private func label(_ action: ConnectAction) -> String {
        switch action {
        case .tryAgain: return "Try Again"
        case .openLocalDevVPN: return "Open LocalDevVPN"
        case .getLocalDevVPN: return "Get LocalDevVPN"
        case .setUp: return "Set Up"
        case .pairAgain: return "Pair Again"
        case .cancelStart: return "Cancel"
        }
    }

    private func run(_ action: ConnectAction) {
        switch action {
        case .tryAgain: c.retryStart(machine)
        case .openLocalDevVPN:
            // A connect that ended opens the VPN by itself when it starts again.
            if progress.failure == .vpnStalled || Readiness.shared.facts.vpnConnected { LocalDevVPN.open() } else { c.retryStart(machine) }
        case .getLocalDevVPN: LocalDevVPN.open()
        case .setUp: JITCoordinator.shared.showSetup = true
        case .pairAgain:
            Readiness.shared.pairAgain()
            JITCoordinator.shared.showSetup = true
        case .cancelStart: cancel()
        }
    }

    private func cancel() {
        if progress.cancelWay == .forceStop { confirmStop = true } else { c.abandonStart(machine.id, way: progress.cancelWay) }
    }
}

/// Side by side, or one below the other at accessibility text sizes.
struct AdaptiveRow<Content: View>: View {
    @ViewBuilder var content: Content
    @Environment(\.dynamicTypeSize) private var type

    var body: some View {
        let layout = type.isAccessibilitySize ? AnyLayout(VStackLayout(spacing: 10)) : AnyLayout(HStackLayout(spacing: 10))
        layout { content }
    }
}

/// The last lines of the log, as they come.
private struct StartLog: View {
    @Environment(\.dismiss) private var dismiss

    var body: some View {
        NavigationStack {
            GeometryReader { geo in
                TimelineView(.periodic(from: .now, by: 1)) { _ in
                    LogBox(lines: TuxLog.recentLines(200), height: max(geo.size.height - 24, 100)).padding(12)
                }
            }
            .navigationTitle("Log")
            .navigationBarTitleDisplayMode(.inline)
            .toolbar {
                ToolbarItem(placement: .cancellationAction) { ShareLink(item: TuxLog.logFileURL) }
                ToolbarItem(placement: .confirmationAction) { Button("Done") { dismiss() } }
            }
        }
    }
}
