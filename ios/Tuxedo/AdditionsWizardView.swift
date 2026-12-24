// SPDX-License-Identifier: GPL-2.0-or-later
import SwiftUI
import UIKit

/// Presents the wizard as New Machine is: a full-screen cover on iPhone, a sheet on iPad.
struct AdditionsWizardPresenter: ViewModifier {
    @Binding var request: AdditionsWizardRequest?
    let additions: TuxAdditions
    /// Types a line into the console (the paste path of Sharing.swift).
    let typeCommand: (String) -> Void

    // Both presenters stay on the session's view: a branch would build that view, and its Metal layer, again.
    func body(content: Content) -> some View {
        content
            .sheet(item: Device.isPad ? $request : .constant(nil)) { wizard($0).modifier(PageSheet()) }
            .fullScreenCover(item: Device.isPad ? .constant(nil) : $request) { wizard($0) }
    }

    private func wizard(_ r: AdditionsWizardRequest) -> some View {
        AdditionsWizardView(additions: additions, request: r, typeCommand: typeCommand, close: { request = nil })
    }

    private struct PageSheet: ViewModifier {
        func body(content: Content) -> some View {
            if #available(iOS 18, *) { content.presentationSizing(.page) } else { content }
        }
    }
}

/// The Tuxedo Additions wizard (docs/guest-additions-design.md, section 8): one page of choices, then the job and its
/// result. The rules are AdditionsWizardModel's; this file only draws them, with the parts of New Machine and the first start.
struct AdditionsWizardView: View {
    @ObservedObject var additions: TuxAdditions
    let request: AdditionsWizardRequest
    let typeCommand: (String) -> Void
    let close: () -> Void

    @State private var model: AdditionsWizardModel
    @State private var waited = false
    @State private var cancelling = false
    /// nil until the page appears: an empty field starts visible.
    @State private var showPassword: Bool?
    @Environment(\.dynamicTypeSize) private var type
    @Environment(\.scenePhase) private var scenePhase

    init(additions: TuxAdditions, request: AdditionsWizardRequest, typeCommand: @escaping (String) -> Void, close: @escaping () -> Void) {
        self.additions = additions
        self.request = request
        self.typeCommand = typeCommand
        self.close = close
        // A running job, or a finished one whose page the person has not left. A job that ended with no done is dead.
        var start = request.step
        if let job = additions.wizardJob {
            if job.done != nil { start = .done } else if !job.over { start = .progress }
        }
        _model = State(initialValue: Self.model(additions, start: start))
    }

    private static func model(_ additions: TuxAdditions, start: AdditionsStep?) -> AdditionsWizardModel {
        var m = AdditionsWizardModel(caps: additions.state.caps, guestProtocol: additions.state.report?.protocolVersion,
                                     versions: additions.versions, catalogue: additions.catalogue, start: start)
        m.swapEstimateMB = SwapDisk.estimateMB(additions.machineRecord)
        return m
    }

    var body: some View {
        NavigationStack(path: $model.path) {
            root
                .navigationTitle(model.step == .progress || model.step == .done ? "" : model.step.title)
                .navigationBarTitleDisplayMode(.inline)
                .toolbar { ToolbarItem(placement: .cancellationAction) { Button(closeTitle, action: closeTapped) } }
                .navigationDestination(for: AdditionsStep.self) { page in
                    Form { form(page) }
                        .navigationTitle(page.title)
                        .navigationBarTitleDisplayMode(.inline)
                        .scrollDismissesKeyboard(.interactively)
                }
        }
        .onAppear {
            if showPassword == nil { showPassword = model.password.isEmpty }
            additions.wizardOpened(showingJob: model.step == .progress || model.step == .done)
            additions.insert() // the engine decides: a second call does nothing
        }
        .onDisappear { model.wipeSecrets() }
        .onChange(of: additions.state.report) { _, report in model.update(report: report) }
        .onChange(of: additions.wizardJob?.over == true) { _, over in // done, cancelled before pickup, refused, no answer
            if over && model.step == .progress { model.jobFinished() }
        }
        .task(id: model.step == .connect) {
            waited = false
            guard model.step == .connect else { return }
            try? await Task.sleep(nanoseconds: UInt64(AdditionsPolicy.connectWait * 1_000_000_000))
            waited = !Task.isCancelled
        }
        .interactiveDismissDisabled()
    }

    private var closeTitle: String {
        switch model.step {
        case .progress: return "Hide"
        case .done: return "Close"
        default: return request.intro ? "Not Now" : "Cancel"
        }
    }

    private func closeTapped() {
        model.wipeSecrets()
        if model.step == .done { additions.finishJob() }
        if request.intro, model.step == .connect || model.step == .account { additions.dismissPrompt() }
        close()
    }

    @ViewBuilder private var root: some View {
        switch model.step {
        case .connect: connect
        case .progress: progress
        case .done: done
        case .account, .applications, .ssh, .swap: choices
        }
    }

    // MARK: Connect

    private var connect: some View {
        AdditionsJobPage(title: "Connect to Linux", subtitle: nil, rows: [AdditionsJobRow(id: 0, title: AdditionsText.waitingForAgent, state: problem == nil ? .running : .failed)],
                         reason: problem ?? (waited ? AdditionsText.noAnswerYet : nil), log: [], logOpen: false) {
            if waited, additions.hasMedia { AdditionsCard { AdditionsCommand { typeCommand(AdditionsPolicy.bootstrapCommand) } } }
        } buttons: {
            if waited, additions.hasMedia { WideButton("Ask Again") { additions.askAgain() } }
        }
    }

    private var problem: String? { additions.hasMedia ? additions.lastError ?? additions.state.badMedia : AdditionsText.notInThisApp }

    // MARK: The choices

    private var busy: Bool { additions.state.running || additions.update?.active == true }

    private var choices: some View {
        Form {
            if let stop = model.blocker ?? problem ?? (busy ? AdditionsText.jobRunning : nil) {
                Section { Label { Text(stop) } icon: { Image(systemName: "exclamationmark.triangle.fill").foregroundStyle(.orange) } }
            }
            account
            if model.accountMode != .unchanged { accountSwitches }
            if model.showsDesktops { desktops }
            extras
            job
        }
        .scrollDismissesKeyboard(.interactively)
        .safeAreaInset(edge: .bottom) {
            ActionBar {
                WideButton("Run Job", action: startJob)
                    .disabled(busy || !additions.hasMedia || model.job() == nil)
            }
        }
    }

    private func startJob() {
        guard let job = model.job() else { return }
        if additions.start(job: job, titles: model.reviewLines.map(\.title)) { model.jobStarted() }
    }

    /// The pages of applications, SSH and swap.
    @ViewBuilder private func form(_ page: AdditionsStep) -> some View {
        switch page {
        case .applications: applications
        case .ssh: ssh
        case .swap: swap
        case .connect, .account, .progress, .done: EmptyView()
        }
    }

    private var account: some View {
        Section {
            ForEach(model.accountModes, id: \.self) { mode in
                radio(modeTitle(mode), detail: modeDetail(mode), selected: model.accountMode == mode) { model.accountMode = mode }
            }
            if model.accountMode == .new {
                field("User") {
                    TextField("User", text: $model.userName)
                        .textInputAutocapitalization(.never).autocorrectionDisabled()
                }
            }
            if model.accountMode != .unchanged {
                field("Password") {
                    HStack(spacing: 8) {
                        Group {
                            if shown {
                                TextField(hasPassword ? "Unchanged" : "Password", text: $model.password).textInputAutocapitalization(.never).autocorrectionDisabled()
                            } else {
                                SecureField(hasPassword ? "Unchanged" : "Password", text: $model.password)
                            }
                        } // no textContentType: iOS must not offer to save the password
                        Button(shown ? "Hide" : "Show") { showPassword = !(showPassword ?? true) }
                            .buttonStyle(.borderless).fontWeight(.semibold).frame(minWidth: 44, minHeight: 44)
                            .accessibilityLabel(shown ? "Hide password" : "Show password")
                    }
                }
            }
            field("Host Name") {
                TextField(model.caps?.hostname.isEmpty == false ? model.caps!.hostname : "Unchanged", text: $model.hostName)
                    .textInputAutocapitalization(.never).autocorrectionDisabled()
            }
        } header: {
            Text("Account").textCase(nil)
        } footer: {
            VStack(alignment: .leading, spacing: 6) {
                ForEach(model.problems(for: .account), id: \.self) { warning($0) }
                if model.accountMode != .unchanged { Text(AdditionsText.passwordNote + (hasPassword ? " " + AdditionsText.keepPassword : "")) }
                if model.caps?.account?.autologin == "root" { Text(AdditionsText.rootShellNote) }
            }
        }
    }

    private var hasPassword: Bool { model.accountMode == .existing && model.caps?.account?.passwordSet == true }
    /// Hidden while the app switcher takes its picture.
    private var shown: Bool { (showPassword ?? true) && scenePhase == .active }

    private func modeTitle(_ mode: AdditionsAccountMode) -> String {
        switch mode {
        case .existing: return model.existingName ?? AdditionsPolicy.defaultUser
        case .new: return "New Account"
        case .unchanged: return "No Change"
        }
    }

    private func modeDetail(_ mode: AdditionsAccountMode) -> String? {
        switch mode {
        case .existing: return model.caps?.account?.passwordSet == true ? "Has a password" : "No password"
        case .new: return model.hasStockAccount ? "Renames tux and keeps uid 1000" : "Created with useradd"
        case .unchanged: return nil
        }
    }

    private var accountSwitches: some View {
        Section {
            SwitchRow(title: "sudo", subtitle: "Member of the sudo group", on: $model.sudo)
            SwitchRow(title: "Console Autologin", subtitle: "ttyAMA0 and tty1 without a password", on: $model.autologin)
            SwitchRow(title: "Lock Root", subtitle: "passwd -l root", on: $model.lockRoot)
        } footer: {
            VStack(alignment: .leading, spacing: 6) { ForEach(model.accountWarnings, id: \.self) { warning($0) } }
        }
    }

    private var desktops: some View {
        Section {
            ForEach(model.desktopChoices) { c in
                radio(c.title, detail: c.disabledReason ?? c.detail, value: c.sizeMB > 0 ? AdditionsCatalogue.sizeText(c.sizeMB) : nil,
                      selected: c.selected, enabled: c.disabledReason == nil) { model.chooseDesktop(c.id) }
            }
        } header: {
            Text("Desktop").textCase(nil)
        }
    }

    private var extras: some View {
        Section {
            ForEach(model.pages) { page in
                NavigationLink(value: page) { LabeledContent(page.title, value: model.summary(page)) }
            }
            if model.showsAdditions {
                SwitchRow(title: "Tuxedo Packages", subtitle: model.additionsChanges.map(AdditionsUpdate.line).joined(separator: "\n"), on: $model.installAdditions)
            }
            SwitchRow(title: "Upgrade Debian Packages", subtitle: model.network ? "apt-get upgrade" : AdditionsText.noNetwork, on: $model.systemUpdate)
                .disabled(!model.network)
        } footer: {
            VStack(alignment: .leading, spacing: 6) {
                ForEach(model.problems(for: .ssh), id: \.self) { warning($0) }
                if let text = model.spaceText { Text(text) }
                if let text = model.spaceWarning { warning(text) }
            }
        }
    }

    /// What the job does, in order: there is no page after this one.
    private var job: some View {
        Section {
            if model.reviewLines.isEmpty { Text(AdditionsText.nothingToDo).foregroundStyle(.secondary) }
            ForEach(Array(model.reviewLines.enumerated()), id: \.offset) { _, line in
                RowLabel(title: line.title, subtitle: line.detail.isEmpty ? nil : line.detail).accessibilityElement(children: .combine)
            }
            if model.needsRestart { Toggle(AdditionsText.restartToggle, isOn: $model.restartAfter) }
        } header: {
            Text("Job").textCase(nil)
        }
    }

    // MARK: Applications, SSH, swap

    @ViewBuilder private var applications: some View {
        if !model.network {
            Section { Label { Text(AdditionsText.noNetwork) } icon: { Image(systemName: "exclamationmark.triangle.fill").foregroundStyle(.orange) } }
        }
        ForEach(model.catalogue?.appGroups ?? [], id: \.group) { group in
            Section {
                ForEach(model.appChoices(group: group.group)) { c in
                    let installed = c.disabledReason == AdditionsText.installed
                    radio(c.title, detail: installed ? AdditionsText.installed : nil, value: installed ? nil : AdditionsCatalogue.sizeText(c.sizeMB),
                          selected: c.selected || installed, enabled: c.disabledReason == nil, many: true) { model.toggleApp(c.id) }
                }
            } header: {
                Text(AdditionsCatalogue.groupTitle(group.group)).textCase(nil)
            }
        }
    }

    @ViewBuilder private var ssh: some View {
        Section {
            SwitchRow(title: "SSH", subtitle: model.caps?.ssh?.installed == false ? "Installs openssh-server from the CD" : "ssh.service", on: $model.sshEnabled)
            if model.sshEnabled {
                field("Port") { TextField("22", text: $model.sshPortText).keyboardType(.numberPad).monospacedDigit() }
                SwitchRow(title: "Password Login", on: $model.sshPasswordLogin)
            }
        } footer: {
            VStack(alignment: .leading, spacing: 6) {
                ForEach(model.problems(for: .ssh), id: \.self) { warning($0) }
                Text("PermitRootLogin stays off. The Network page forwards the port to this \(Device.name).")
            }
        }
        if model.sshEnabled {
            Section {
                TextField("ssh-ed25519 AAAA…", text: $model.sshKey, axis: .vertical)
                    .font(.system(.footnote, design: .monospaced))
                    .lineLimit(3...8)
                    .textInputAutocapitalization(.never).autocorrectionDisabled()
                    .accessibilityLabel("Public key")
                Button {
                    if let text = UIPasteboard.general.string { model.sshKey = AdditionsPolicy.trimmedKey(text) }
                } label: { Label("Paste", systemImage: "doc.on.clipboard") }
            } header: {
                Text("Public Key").textCase(nil)
            } footer: {
                Text("Appended to ~/.ssh/authorized_keys.")
            }
        }
    }

    @ViewBuilder private var swap: some View {
        Section {
            SwitchRow(title: "Swap Disk", subtitle: model.swapEstimateMB > 0 ? "/dev/vda0, up to \(AdditionsCatalogue.sizeText(Int(model.swapEstimateMB)))" : "No free storage for it now",
                      on: $model.swapDisk)
        } footer: {
            VStack(alignment: .leading, spacing: 6) {
                Text("A mapped file on the \(Device.name), sized at each start.")
                if model.swapDisk && model.caps?.swap?.tuxDevice != true { Text("The disk appears after a restart of Linux.") }
            }
        }
        if let removable = model.caps?.swap?.removable, model.swapDisk, !removable.isEmpty {
            Section {
                ForEach(removable, id: \.path) { d in
                    SwitchRow(title: d.path, subtitle: swapDetail(d), on: Binding(get: { model.swapRemove.contains(d.path) },
                                                                                set: { _ in model.toggleSwapRemove(d.path) }))
                }
            } header: {
                Text("Remove Old Swap").textCase(nil)
            } footer: {
                Text("The job runs swapoff on each. It deletes swap files and keeps swap partitions.")
            }
        }
    }

    private func swapDetail(_ d: AdditionsSwap.Device) -> String {
        var parts = [d.kind == "partition" ? "Partition" : "File", AdditionsCatalogue.sizeText(d.sizeMB)]
        if d.active { parts.append("\(AdditionsCatalogue.sizeText(d.usedMB)) in use") }
        return parts.joined(separator: ", ")
    }

    // MARK: Progress and the result

    private var rows: [AdditionsJobRow] { AdditionsJobRow.rows(additions.plan, additions.wizardJob, additions.times) }

    private var progress: some View {
        let job = additions.wizardJob
        var rows = rows
        if job?.steps.isEmpty != false, !rows.isEmpty { // the agent has not started the first step
            rows.insert(AdditionsJobRow(id: -1, title: AdditionsText.waitingForAgent, state: .running), at: 0)
        }
        return AdditionsJobPage(title: "Running the job", subtitle: "Step \((job?.currentStep(of: additions.plan.count) ?? 0) + 1) of \(max(additions.plan.count, 1))",
                                rows: rows, log: additions.logLines, logOpen: true) { EmptyView() } buttons: {
            AdditionsCancelBar(cancelling: cancelling) {
                cancelling = true
                additions.cancel()
            }
        }
    }

    private var done: some View {
        let job = additions.wizardJob
        let ok = job?.done?.ok == true
        let restarts = ok && model.restartsAfter
        return AdditionsJobPage(title: ok ? "Job done" : failedTitle, subtitle: restarts ? "Linux restarts now." : job?.done?.reboot == true ? "The change needs a restart of Linux." : nil,
                                rows: rows.map { var r = $0; if ok, r.state == .waiting { r.state = .done }; return r },
                                reason: ok ? nil : failureReason, log: additions.logLines, logOpen: !ok) {
            if let info = job?.done?.info {
                if !info.ips.isEmpty { facts("Addresses", info.ips) }
                if !info.sshFingerprints.isEmpty { facts("SSH Host Keys", info.sshFingerprints) }
            }
        } buttons: {
            if ok, job?.done?.reboot == true, !restarts, !additions.isDemo || request.step == .done {
                WideButton("Restart Linux") {
                    let machine = additions.machineRecord
                    closeTapped()
                    if let machine { MachinesController.shared.restart(machine) }
                }
                AdditionsLink(title: "Later", action: closeTapped)
            } else if ok {
                WideButton("Done", action: closeTapped)
                AdditionsLink(title: AdditionsText.ejectShort) {
                    additions.eject()
                    closeTapped()
                }
            } else {
                WideButton("Change Choices") { // the newest report sets the defaults, and the password is typed again
                    additions.finishJob()
                    cancelling = false
                    model = Self.model(additions, start: .account)
                }
            }
        }
    }

    private var failedTitle: String {
        additions.wizardJob?.stopped == .cancelled || cancelling ? AdditionsText.cancelled : AdditionsText.failed
    }

    private var failureReason: String? {
        switch additions.wizardJob?.stopped {
        case .noAnswer?: return AdditionsText.noAnswerHelp
        case .badMedia(let why)?: return AdditionsText.sentence(why)
        case .cancelled?, nil: return nil
        }
    }

    private func facts(_ title: String, _ items: [String]) -> some View {
        AdditionsCard {
            Text(title).font(.headline)
            ForEach(items, id: \.self) { FingerprintText(text: $0).accessibilityLabel($0) }
        }
    }

    // MARK: Pieces

    /// A row that is a choice, as the systems of New Machine. `many`: a check for each, not one of a set.
    private func radio(_ title: String, detail: String?, value: String? = nil, selected: Bool, enabled: Bool = true, many: Bool = false,
                       _ action: @escaping () -> Void) -> some View {
        Button(action: action) {
            HStack(spacing: 12) {
                Image(systemName: selected ? (many ? "checkmark.circle.fill" : "largecircle.fill.circle") : "circle")
                    .font(.title3).foregroundStyle(selected ? AnyShapeStyle(.tint) : AnyShapeStyle(.secondary))
                    .accessibilityHidden(true)
                VStack(alignment: .leading, spacing: 2) {
                    Text(title).fontWeight(selected ? .semibold : .regular).foregroundStyle(.primary)
                    if let detail { Text(detail).font(.footnote).foregroundStyle(.secondary) }
                }
                Spacer(minLength: 8)
                if let value { Text(value).font(.subheadline).monospacedDigit().foregroundStyle(.secondary) }
            }
            .frame(minHeight: 44)
            .contentShape(Rectangle())
        }
        .buttonStyle(.plain)
        .disabled(!enabled)
        .opacity(enabled ? 1 : 0.5)
        .accessibilityElement(children: .ignore)
        .accessibilityLabel([title, detail, value].compactMap { $0 }.joined(separator: ", "))
        .accessibilityAddTraits(selected ? [.isButton, .isSelected] : .isButton)
    }

    /// Large text puts the value under its name.
    @ViewBuilder private func field<C: View>(_ title: String, @ViewBuilder _ content: () -> C) -> some View {
        if type.isAccessibilitySize {
            VStack(alignment: .leading, spacing: 4) {
                Text(title).accessibilityHidden(true)
                content()
            }
        } else {
            LabeledContent { content().multilineTextAlignment(.trailing) } label: { Text(title) }
        }
    }

    private func warning(_ text: String) -> some View {
        Label { Text(text).foregroundStyle(.primary) } icon: { Image(systemName: "exclamationmark.triangle.fill").foregroundStyle(.orange) }
            .font(.footnote)
            .accessibilityLabel("Warning, \(text)")
    }
}

/// A fingerprint or an address: monospaced, and it wraps by character with no hyphen. SwiftUI's Text puts a hyphen
/// into a long word it breaks, and a hyphen in a fingerprint reads as part of it. A UITextView does not hyphenate,
/// and its text can be selected and copied exactly.
private struct FingerprintText: UIViewRepresentable {
    let text: String

    func makeUIView(context: Context) -> UITextView {
        let view = UITextView()
        view.isEditable = false
        view.isSelectable = true
        view.isScrollEnabled = false
        view.backgroundColor = .clear
        view.textContainerInset = .zero
        view.textContainer.lineFragmentPadding = 0
        view.textContainer.lineBreakMode = .byCharWrapping
        view.adjustsFontForContentSizeCategory = true
        view.setContentHuggingPriority(.defaultLow, for: .horizontal)
        view.setContentCompressionResistancePriority(.defaultLow, for: .horizontal)
        return view
    }

    func updateUIView(_ view: UITextView, context: Context) {
        let size = UIFont.preferredFont(forTextStyle: .footnote).pointSize
        view.font = UIFontMetrics(forTextStyle: .footnote).scaledFont(for: .monospacedSystemFont(ofSize: size, weight: .regular))
        view.textColor = .label
        if view.text != text { view.text = text }
    }

    func sizeThatFits(_ proposal: ProposedViewSize, uiView: UITextView, context: Context) -> CGSize? {
        let width = proposal.width ?? 320
        return CGSize(width: width, height: uiView.sizeThatFits(CGSize(width: width, height: .greatestFiniteMagnitude)).height)
    }
}
