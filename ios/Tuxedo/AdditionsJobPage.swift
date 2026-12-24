// SPDX-License-Identifier: GPL-2.0-or-later
import SwiftUI

/// One step of a job, as the first start's checklist draws one.
struct AdditionsJobRow: Identifiable {
    var id: Int
    var title: String
    var state = StageRow.State.waiting
    var note: String?
    var percent: Int?
    var time: AdditionsStepTime?

    /// The steps of the job that the app set, from what the agent said about each.
    static func rows(_ titles: [String], _ job: AdditionsJobProgress?, _ times: [Int: AdditionsStepTime]) -> [AdditionsJobRow] {
        titles.enumerated().map { i, title in
            let step = job?.steps[i]
            var row = AdditionsJobRow(id: i, title: title, time: times[i])
            switch step?.status {
            case nil: row.state = .waiting
            case .running: row.state = .running
            case .ok: row.state = .done
            case .failed: row.state = .failed
            case .skipped: row.state = .waiting // the note says why
            }
            if let step, !step.message.isEmpty, step.status != .running || step.message == "Waiting for the internet" { row.note = step.message }
            row.percent = step?.status == .running ? step?.pct : nil
            return row
        }
    }
}

/// The page of a job: the same header, cards, log and buttons as the first start (SetupPage).
struct AdditionsJobPage<Extra: View, Buttons: View>: View {
    var title: String
    var subtitle: String?
    var rows: [AdditionsJobRow]
    /// Why it failed, under the failed step.
    var reason: String?
    var log: [String]
    @State var logOpen: Bool
    @ViewBuilder var extra: Extra
    @ViewBuilder var buttons: Buttons
    @Environment(\.dynamicTypeSize) private var type

    private var active: AdditionsJobRow? { rows.first { $0.state == .running } ?? rows.first { $0.state == .failed } }

    var body: some View {
        VStack(spacing: 0) {
            ScrollView {
                VStack(alignment: .leading, spacing: 18) {
                    VStack(alignment: .leading, spacing: 4) {
                        Text(title).font(.title.weight(.bold)).accessibilityAddTraits(.isHeader)
                        if let subtitle { Text(subtitle).foregroundStyle(.secondary).monospacedDigit() }
                    }
                    .fixedSize(horizontal: false, vertical: true)
                    .padding(.horizontal, 4)
                    if active != nil || reason != nil { AdditionsCard { activePart; logPart } }
                    let rest = rows.filter { $0.id != active?.id }
                    if !rest.isEmpty { AdditionsCard { ForEach(rest) { stage($0) } } }
                    if active == nil, reason == nil, !log.isEmpty { AdditionsCard { logPart } }
                    extra
                    // Large text: the buttons scroll with the page, so they never cover a line.
                    if type.isAccessibilitySize { bar }
                }
                .padding(16)
                .frame(maxWidth: 600)
                .frame(maxWidth: .infinity)
            }
            if !type.isAccessibilitySize {
                bar.padding(.horizontal, 16).padding(.vertical, 8).frame(maxWidth: 600).frame(maxWidth: .infinity)
            }
        }
        .background(Color(uiColor: .systemGroupedBackground))
    }

    private var bar: some View { VStack(spacing: 8) { buttons } }

    @ViewBuilder private var activePart: some View {
        if let active {
            stage(active)
            if let percent = active.percent {
                ProgressView(value: Double(percent) / 100)
                    .accessibilityLabel(active.title)
                    .accessibilityValue("\(percent) percent")
            }
        }
        if let reason { Text(reason).font(.subheadline).fixedSize(horizontal: false, vertical: true) }
    }

    @ViewBuilder private var logPart: some View {
        if !log.isEmpty {
            if logOpen { LogBox(lines: log, height: 140) }
            HStack(spacing: 10) {
                WideButton(logOpen ? "Hide Log" : "Show Log", kind: .plain) { logOpen.toggle() }
                WideButton("Copy", symbol: "doc.on.doc", kind: .plain) { UIPasteboard.general.string = log.joined(separator: "\n") }
                    .accessibilityLabel("Copy the log")
            }
        }
    }

    private func stage(_ row: AdditionsJobRow) -> some View {
        TimelineView(.periodic(from: .now, by: 1)) { t in
            let seconds = row.time.map { $0.seconds(now: t.date) }
            StageRow(title: row.title, state: row.state, note: row.note,
                     time: seconds.map { row.state == .running ? FirstStartText.clock($0) : FirstStartText.took($0) })
        }
    }
}

/// The card of the checklist pages.
struct AdditionsCard<Content: View>: View {
    @ViewBuilder var content: Content

    var body: some View {
        VStack(alignment: .leading, spacing: 14) { content }
            .padding(16)
            .frame(maxWidth: .infinity, alignment: .leading)
            .background(Color(uiColor: .secondarySystemGroupedBackground), in: RoundedRectangle(cornerRadius: 24, style: .continuous))
    }
}

/// The second action of a page, under the wide button.
struct AdditionsLink: View {
    var title: String
    var action: () -> Void

    var body: some View {
        Button(action: action) { Text(title).fontWeight(.semibold).frame(maxWidth: .infinity, minHeight: 44) }.buttonStyle(.borderless)
    }
}

/// While a job runs: a line and the red Cancel, as on the first start's page.
struct AdditionsCancelBar: View {
    var cancelling: Bool
    var cancel: () -> Void
    @State private var confirm = false
    @Environment(\.dynamicTypeSize) private var type

    var body: some View {
        let layout = type.isAccessibilitySize ? AnyLayout(VStackLayout(alignment: .leading, spacing: 8)) : AnyLayout(HStackLayout(spacing: 12))
        layout {
            Text(AdditionsText.keepOpen).font(.subheadline).foregroundStyle(.secondary).frame(maxWidth: .infinity, alignment: .leading)
            Button(cancelling ? "Cancelling…" : "Cancel Job", role: .destructive) { confirm = true }
                .fontWeight(.semibold).buttonStyle(.bordered).tint(.red).buttonBorderShape(.capsule).controlSize(.large)
                .disabled(cancelling)
        }
        .alert(AdditionsText.cancelTitle, isPresented: $confirm) {
            Button("Cancel Job", role: .destructive, action: cancel)
            Button("Keep Running", role: .cancel) {}
        } message: { Text(AdditionsText.cancelMessage) }
    }
}

/// The command that installs tux-guest from the CD, for a guest whose agent does not answer.
struct AdditionsCommand: View {
    /// nil: no console to type into from here.
    var type: (() -> Void)?

    var body: some View {
        Text(AdditionsPolicy.bootstrapCommand)
            .font(.system(.footnote, design: .monospaced)).foregroundStyle(Color(white: 0.9))
            .textSelection(.enabled)
            .fixedSize(horizontal: false, vertical: true)
            .frame(maxWidth: .infinity, alignment: .leading)
            .padding(10)
            .background(Color(red: 0.09, green: 0.094, blue: 0.11), in: RoundedRectangle(cornerRadius: 12, style: .continuous))
            .accessibilityLabel("Command")
            .accessibilityValue(AdditionsPolicy.bootstrapCommand)
        HStack(spacing: 10) {
            if let type { WideButton("Type", kind: .plain, action: type).accessibilityLabel("Type the command in the console") }
            WideButton("Copy", symbol: "doc.on.doc", kind: .plain) { UIPasteboard.general.string = AdditionsPolicy.bootstrapCommand }
                .accessibilityLabel("Copy the command")
        }
    }
}

// MARK: The update

/// The sheet of an update: its steps, the log, and the result.
struct AdditionsUpdateSheet: View {
    @ObservedObject var additions: TuxAdditions
    var typeCommand: () -> Void
    var restart: () -> Void
    @State private var cancelling = false
    @Environment(\.dismiss) private var dismiss

    var body: some View {
        NavigationStack {
            Group { if let update = additions.update { page(update) } else { Color.clear } }
                .navigationBarTitleDisplayMode(.inline)
                .toolbar {
                    ToolbarItem(placement: .cancellationAction) {
                        Button(additions.update?.active == true ? "Hide" : "Close") { leave() }
                    }
                }
        }
        .presentationDetents([.large])
        .interactiveDismissDisabled(additions.update?.active == true)
        .onChange(of: additions.update?.active) { _, active in if active != true { cancelling = false } }
    }

    private static var opensLog: Bool {
        #if DEBUG
        return AdditionsDebug.opensLog
        #else
        return false
        #endif
    }

    private func leave() {
        additions.closeUpdate() // does nothing while it runs
        dismiss()
    }

    private func page(_ u: AdditionsUpdate) -> some View {
        AdditionsJobPage(title: u.title, subtitle: subtitle(u), rows: rows(u), reason: u.failure.map(AdditionsUpdate.reason),
                         log: additions.logLines, logOpen: Self.opensLog) {
            if u.failure == .noAgent { AdditionsCard { AdditionsCommand(type: typeCommand) } }
        } buttons: { buttons(u) }
    }

    private func subtitle(_ u: AdditionsUpdate) -> String? {
        switch u.outcome {
        case .updated? where additions.restartNeeded: return "tux-status and the session helpers run the old version until Linux restarts."
        case nil, .updated?: return u.changes.isEmpty ? nil : u.changes.map(AdditionsUpdate.line).joined(separator: "\n")
        case .upToDate?: return AdditionsPolicy.guestVersion(additions.state.caps).map { "tux-guest \($0)" }
        case .failed?: return nil
        }
    }

    private func rows(_ u: AdditionsUpdate) -> [AdditionsJobRow] {
        var agent = AdditionsJobRow(id: -1, title: "Start the agent", state: .done)
        var install = AdditionsJobRow.rows([AdditionsText.installStep], u.jobID == nil ? nil : additions.state.job, additions.times)[0]
        install.note = nil
        switch u.phase {
        case .agent:
            agent.state = .running
            agent.note = "Linux checks the media signature"
        case .install:
            if install.state == .waiting { install.state = .running }
        case .finished(.updated): install.state = .done
        case .finished(.upToDate): return []
        case .finished(.failed(let why)):
            switch why {
            case .media, .refused, .noAgent, .silent, .notSent: if u.jobID == nil { agent.state = .failed } else { install.state = .failed }
            case .cancelled, .machineStopped, .step, .unchanged: if u.jobID == nil { agent.state = .failed } else { install.state = .failed }
            }
        }
        return [agent, install]
    }

    @ViewBuilder private func buttons(_ u: AdditionsUpdate) -> some View {
        switch u.outcome {
        case nil:
            AdditionsCancelBar(cancelling: cancelling) {
                cancelling = true
                additions.cancelUpdate()
            }
        case .updated? where additions.restartNeeded:
            WideButton("Restart Linux") { leave(); restart() }
            AdditionsLink(title: "Later") { leave() }
        case .updated?, .upToDate?, .failed(.machineStopped)?:
            WideButton("Done") { leave() }
        case .failed?:
            WideButton("Try Again") { additions.startUpdate() }
        }
    }
}
