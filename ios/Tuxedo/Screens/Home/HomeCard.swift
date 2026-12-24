// SPDX-License-Identifier: GPL-2.0-or-later
import SwiftUI

/// What the card shows of the session, from the owner and the controller (a debug fixture makes its own).
struct CardLive {
    var vitals: Vitals?
    var started = Date()
    var shutdownSince: Date?
    var keptWaiting: Date?
}

/// The large card of the home screen: the machine that runs, else the one used last.
struct HomeCard: View {
    let machine: VirtualMachine
    let state: ListRowState
    let display: RowDisplay
    var allowPicture = false
    var connecting = false
    var live = CardLive()
    @ObservedObject private var c = MachinesController.shared

    private var kind: HomeLogic.CardKind { HomeLogic.kind(state, connecting: connecting) }
    /// The end this card explains: none for an end the person asked for.
    private var run: LastRun? { machine.lastRun.flatMap { $0.cause == .asked ? nil : $0 } }
    private var picture: UIImage? {
        guard allowPicture, state != .diskMissing else { return nil }
        return ThumbnailCache.shared.image(at: MachinePreview.file(for: machine))
    }

    var body: some View {
        VStack(spacing: 0) {
            if kind != .stopped { pictureArea }
            VStack(alignment: .leading, spacing: 14) {
                header
                content
            }
            .padding(16)
        }
    }

    // MARK: Picture

    private var pictureArea: some View {
        let picture = picture
        return ZStack {
            Rectangle().fill(.quaternary)
            if let picture {
                // A tall phone screen: its top says more than its middle
                Color.clear.overlay(alignment: .top) { Image(uiImage: picture).resizable().scaledToFill() }.clipped()
                    .accessibilityElement()
                    .accessibilityLabel("Last picture of \(machine.name)")
            } else {
                Image(systemName: "terminal").font(.largeTitle).foregroundStyle(.tertiary).accessibilityHidden(true)
            }
            if kind == .shuttingDown { Color.black.opacity(0.45) }
        }
        .frame(height: picture == nil ? 120 : 196)
        .overlay(alignment: .bottomLeading) { if state == .running { badge } }
    }

    private var badge: some View {
        TimelineView(.periodic(from: .now, by: 30)) { context in
            HStack(spacing: 7) {
                Circle().fill(.green).frame(width: 9, height: 9).accessibilityHidden(true)
                Text("Running, \(SpanText.string(context.date.timeIntervalSince(live.started)))")
                    .font(.subheadline.weight(.semibold)).monospacedDigit()
            }
            .foregroundStyle(.white)
            .padding(.horizontal, 11).padding(.vertical, 5)
            .background(.black.opacity(0.72), in: Capsule())
            .padding(12)
            .dynamicTypeSize(...DynamicTypeSize.accessibility1) // it sits on the picture
        }
    }

    // MARK: Header

    private var header: some View {
        HStack(alignment: .top, spacing: 8) {
            VStack(alignment: .leading, spacing: 2) {
                Text(machine.name).font(.title2.bold())
                line.font(.subheadline).foregroundStyle(.secondary).monospacedDigit()
            }
            .fixedSize(horizontal: false, vertical: true)
            .accessibilityElement(children: .combine)
            Spacer(minLength: 0)
            Button { c.selection = machine.id } label: {
                Image(systemName: "ellipsis").font(.body.weight(.semibold)).frame(width: 44, height: 44).contentShape(Rectangle())
            }
            .buttonStyle(.borderless)
            .tint(.primary)
            .accessibilityLabel("More for \(machine.name)")
        }
    }

    @ViewBuilder private var line: some View {
        switch kind {
        case .running:
            Text(running)
        case .shuttingDown:
            TimelineView(.periodic(from: .now, by: 1)) { context in
                Text(live.shutdownSince.map { "Shutting down, \(SpanText.string(context.date.timeIntervalSince($0)))" } ?? "Shutting down")
            }
        case .locked:
            Text("Locked")
        case .stopped:
            Text(HomeLogic.stoppedLine(run?.ended, now: Date()))
        case .plain:
            switch state {
            case .off: Text("\(system) · \(HomeLogic.used(machine.lastUsed, now: Date()))")
            case .readyToStart: Text("\(system) · ready to start")
            default:
                HStack(alignment: .firstTextBaseline, spacing: 6) {
                    if display.spinner { ProgressView().controlSize(.small) }
                    else if let symbol = display.symbol { Image(systemName: symbol).foregroundStyle(display.color) }
                    Text(display.text)
                }
            }
        }
    }

    /// "Debian 13, KDE Plasma".
    private var system: String {
        [MachineText.shortSystem(machine.osName), HomeLogic.desktopName(machine.firstStart?.desktop)].compactMap { $0 }.joined(separator: ", ")
    }

    private var running: String {
        if state == .settingUp || state == .updatingAdditions || state == .starting { return display.text }
        guard let v = live.vitals else { return system }
        let load = v.cores.isEmpty ? min(v.cpuPercent, 100) : Int((v.cores.reduce(0, +) / Double(v.cores.count) * 100).rounded())
        var parts = ["CPU \(load)%", "memory \(Self.memory(v.usedMB, of: v.limitMB))"]
        if v.heat > 0 { parts.append("thermal " + HeatText.short(v.heat).lowercased()) }
        return parts.joined(separator: ", ")
    }

    private static func memory(_ usedMB: Int, of limitMB: Int?) -> String {
        guard let limitMB else { return MachineSize.string(Int64(usedMB) << 20) }
        return MachineSize.used(Int64(usedMB) << 20, of: Int64(limitMB) << 20)
    }

    // MARK: State

    @ViewBuilder private var content: some View {
        switch kind {
        case .running:
            AdaptiveRow {
                WideButton("Return") { c.show(machine) }.keyboardShortcut(.defaultAction)
                if state.canShutDown, ListAccess.offered(.shutDown, c.accessFacts(machine)) {
                    WideButton("Shut Down", kind: .destructive) { c.askShutDown(machine) }
                }
            }
        case .shuttingDown:
            TimelineView(.periodic(from: .now, by: 1)) { context in
                if HomeLogic.overdue(since: live.shutdownSince, keptWaiting: live.keptWaiting, now: context.date, wait: SessionMachine.shutdownWait) {
                    VStack(spacing: 14) {
                        warning("Linux has not powered off.", detail: "Force Stop skips sync and unmount. Unsaved work is lost.")
                        AdaptiveRow {
                            WideButton("Force Stop", kind: .destructive) { c.askForceStop(machine) }
                            WideButton("Keep Waiting", kind: .plain) { c.keepWaiting() }
                        }
                    }
                }
            }
        case .locked:
            WideButton("Unlock", symbol: "lock.open") { c.show(machine) }.keyboardShortcut(.defaultAction)
        case .stopped:
            stopped
        case .plain:
            if let progress = display.progress { ProgressView(value: progress).accessibilityLabel(display.text) }
            control
        }
    }

    @ViewBuilder private var control: some View {
        switch display.control {
        case .none:
            EmptyView()
        case .start:
            WideButton("Start", symbol: "bolt") { c.perform(.start, on: machine) }.keyboardShortcut(.defaultAction)
        case .cancelInstallation:
            WideButton("Cancel Installation", kind: .destructive) { c.perform(display.control, on: machine) }
        case .cancel:
            WideButton("Cancel", kind: .plain) { c.perform(display.control, on: machine) }
        case .remove:
            WideButton("Remove", kind: .destructive) { c.perform(display.control, on: machine) }
        case .forceStop:
            WideButton("Force Stop", kind: .destructive) { c.perform(display.control, on: machine) }
        default:
            if let label = display.controlLabel { WideButton(label) { c.perform(display.control, on: machine) } }
        }
    }

    @ViewBuilder private var stopped: some View {
        if let run, let cause = HomeLogic.cause(run) {
            warning(cause) {
                AdaptiveRow {
                    measure("Memory", Self.memory(run.usedMB, of: run.limitMB))
                    measure("Thermal State", HeatText.short(run.heat))
                    measure("Ran for", SpanText.string(run.seconds))
                }
            }
        }
        WideButton("Start", symbol: "bolt") { c.start(machine) }.keyboardShortcut(.defaultAction)
        AdaptiveRow {
            if run?.cause == .memory { WideButton("Lower Memory", kind: .plain) { c.selection = machine.id } }
            // The launch that stopped wrote the log before this one.
            ShareLink(items: Self.logs) {
                Text("Share Log").fontWeight(.semibold).frame(maxWidth: .infinity, minHeight: 28)
            }
            .buttonStyle(.bordered).tint(.primary).buttonBorderShape(.capsule).controlSize(.large)
        }
    }

    private static var logs: [URL] {
        let now = TuxLog.logFileURL
        let before = now.deletingLastPathComponent().appendingPathComponent("tux-prev.log")
        return [now, before].filter { FileManager.default.fileExists(atPath: $0.path) }
    }

    private func measure(_ label: String, _ value: String) -> some View {
        VStack(alignment: .leading, spacing: 1) {
            Text(label).font(.footnote).foregroundStyle(.secondary)
            Text(value).font(.callout.weight(.semibold)).monospacedDigit()
        }
        .frame(maxWidth: .infinity, alignment: .leading)
        .accessibilityElement(children: .combine)
    }

    private func warning(_ title: String, detail: String? = nil) -> some View {
        warning(title) { if let detail { Text(detail).font(.subheadline).foregroundStyle(.secondary).padding(.leading, 28) } }
    }

    private func warning<Below: View>(_ title: String, @ViewBuilder below: () -> Below) -> some View {
        VStack(alignment: .leading, spacing: 10) {
            HStack(alignment: .firstTextBaseline, spacing: 8) {
                Image(systemName: "exclamationmark.triangle").foregroundStyle(.orange).accessibilityHidden(true)
                Text(title).font(.callout.weight(.semibold)).fixedSize(horizontal: false, vertical: true)
            }
            below()
        }
        .padding(14)
        .frame(maxWidth: .infinity, alignment: .leading)
        .background(Color(.systemGroupedBackground), in: RoundedRectangle(cornerRadius: 16, style: .continuous))
    }
}
