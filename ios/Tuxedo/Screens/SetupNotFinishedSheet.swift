// SPDX-License-Identifier: GPL-2.0-or-later
import SwiftUI

/// "Setup Is Not Finished": final states, reasons, one explanation, and what the person can do. Close always leaves it.
struct SetupNotFinishedSheet: View {
    let sheet: SetupSheet
    var details: [String] = []
    /// Label of the prominent button when it runs the steps ("Try Again", or "Start" from the list).
    var tryAgainLabel = FirstStartText.tryAgain
    var primaryAction: () -> Void = {}
    var unlock: () -> Void = {}
    var changeAccount: () -> Void = {}
    var skip: () -> Void = {}
    var close: () -> Void = {}
    @State private var confirmSkip = FirstStartDebug.opens("skip")
    @State private var showDetails = FirstStartDebug.opens("details")

    private var primaryLabel: String {
        switch sheet.primary {
        case .tryAgain: return tryAgainLabel
        case .unlock: return FirstStartText.unlock
        case .changeAccount: return FirstStartText.changeAccount
        }
    }

    private func runPrimary() {
        switch sheet.primary {
        case .tryAgain: primaryAction()
        case .unlock: unlock()
        case .changeAccount: changeAccount()
        }
    }

    var body: some View {
        NavigationStack {
            VStack(spacing: 0) {
                List {
                    Section {
                        ForEach(sheet.rows) { FirstStartRowView(row: $0) }
                    } footer: {
                        VStack(alignment: .leading, spacing: 6) {
                            if let reason = sheet.reason { Text(reason) }
                            Text(sheet.explanation)
                            if let extra = sheet.extra { Text(extra) }
                        }
                    }
                    Section {
                        DisclosureGroup(FirstStartText.showDetails, isExpanded: $showDetails) {
                            Text(details.isEmpty ? FirstStartText.noDetails : details.joined(separator: "\n"))
                                .font(.system(.footnote, design: .monospaced))
                                .textSelection(.enabled)
                            if !details.isEmpty {
                                Button(FirstStartText.copy) { UIPasteboard.general.string = details.joined(separator: "\n") }
                            }
                        }
                    }
                    Section {
                        if sheet.canChangeAccount && sheet.primary != .changeAccount { Button(FirstStartText.changeAccount, action: changeAccount) }
                        Button(FirstStartText.skipSteps, role: .destructive) { confirmSkip = true }
                    }
                }
                FirstStartBar {
                    Button(action: runPrimary) { Text(primaryLabel).frame(maxWidth: .infinity) }.tuxProminent()
                }
            }
            .navigationTitle(sheet.title)
            .navigationBarTitleDisplayMode(.inline)
            .toolbar { ToolbarItem(placement: .cancellationAction) { Button(FirstStartText.close, action: close) } }
            .alert(FirstStartText.skipTitle, isPresented: $confirmSkip) {
                Button(FirstStartText.skipConfirm, role: .destructive, action: skip)
                Button("Cancel", role: .cancel) {}
            } message: { Text(FirstStartText.skipMessage) }
        }
    }
}

/// The same sheet opened from the machine list, with no session: Start runs the steps. It shows for any open plan.
struct SavedSetupSheet: View {
    let machine: VirtualMachine
    @ObservedObject private var c = MachinesController.shared
    @Environment(\.dismiss) private var dismiss
    @State private var askAccount: AccountEdit?

    private var current: VirtualMachine { c.machine(machine.id) ?? machine }

    var body: some View {
        let missing = current.firstStart?.isOpen == true && !FirstBootSecret.exists(machine.id)
        if let data = SetupSheet.saved(plan: current.firstStart, machineName: current.name, passwordMissing: missing,
                                       reason: current.issue?.detail, device: Device.name) {
            SetupNotFinishedSheet(sheet: data, tryAgainLabel: FirstStartText.start, primaryAction: start,
                                  changeAccount: { Task { if await FirstStartAuth.unlock(current.name) { askAccount = AccountEdit(name: current.firstStart?.userName ?? "tux", refused: refused) } } },
                                  skip: { FirstStartSession.skipSaved(machine.id); dismiss() }, close: { dismiss() })
                .sheet(item: $askAccount) { edit in
                    ChangeAccountDetailsSheet(machineName: current.name, userName: edit.name, blocked: edit.refused) { name, password in
                        guard FirstStartSession.changeSaved(machine.id, userName: name, password: password) else { return false }
                        dismiss()
                        c.start(current)
                        return true
                    }
                }
        } else {
            Color.clear.onAppear { dismiss() } // the plan closed meanwhile
        }
    }

    private var refused: Set<String> {
        guard let plan = current.firstStart, plan.steps.contains(where: { $0.id == FirstStartPlan.accountStep && $0.code == "account_refused" }) else { return [] }
        return [plan.userName]
    }

    private func start() {
        Machines.shared.clearIssue(of: machine.id)
        dismiss()
        c.start(current)
    }
}
