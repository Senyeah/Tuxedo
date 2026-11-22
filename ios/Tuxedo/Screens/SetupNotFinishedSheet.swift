// SPDX-License-Identifier: GPL-2.0-or-later
import SwiftUI

/// "Setup Is Not Finished" (design 3.9d): final states, reasons, one explanation, and what the person can do.
struct SetupNotFinishedSheet: View {
    let sheet: SetupSheet
    var details: [String] = []
    var tryAgain: () -> Void = {}
    var changeAccount: () -> Void = {}
    var skip: () -> Void = {}
    @State private var confirmSkip = FirstStartDebug.opens("skip")
    @State private var showDetails = FirstStartDebug.opens("details")

    var body: some View {
        NavigationStack {
            List {
                Section {
                    ForEach(sheet.rows) { FirstStartRowView(row: $0) }
                } footer: {
                    VStack(alignment: .leading, spacing: 6) {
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
                    if sheet.canChangeAccount && sheet.canTryAgain { Button(FirstStartText.changeAccount, action: changeAccount) }
                    Button(FirstStartText.skipSteps, role: .destructive) { confirmSkip = true }
                }
            }
            .navigationTitle(sheet.title)
            .navigationBarTitleDisplayMode(.inline)
            .safeAreaInset(edge: .bottom) {
                Button(action: sheet.canTryAgain ? tryAgain : changeAccount) {
                    Text(sheet.canTryAgain ? FirstStartText.tryAgain : FirstStartText.changeAccount).frame(maxWidth: .infinity)
                }
                .tuxProminent()
                .controlSize(.large)
                .dynamicTypeSize(...DynamicTypeSize.accessibility1)
                .padding(.horizontal, 16)
                .padding(.vertical, 8)
            }
            .alert(FirstStartText.skipTitle, isPresented: $confirmSkip) {
                Button(FirstStartText.skipConfirm, role: .destructive, action: skip)
                Button("Cancel", role: .cancel) {}
            } message: { Text(FirstStartText.skipMessage) }
        }
    }
}

/// The same sheet opened from the machine list, with no session: Try Again starts the machine, which runs the steps.
struct SavedSetupSheet: View {
    let machine: VirtualMachine
    @ObservedObject private var c = MachinesController.shared
    @Environment(\.dismiss) private var dismiss
    @State private var askAccount: AccountEdit?

    private var current: VirtualMachine { c.machine(machine.id) ?? machine }

    var body: some View {
        let missing = current.firstStart?.isOpen == true && !FirstBootSecret.exists(machine.id)
        if let data = SetupSheet.saved(plan: current.firstStart, machineName: current.name, passwordMissing: missing, device: Device.name) {
            SetupNotFinishedSheet(sheet: data, tryAgain: tryAgain,
                                  changeAccount: { Task { if await FirstStartAuth.unlock(current.name) { askAccount = AccountEdit(name: current.firstStart?.userName ?? "tux", refused: refused) } } },
                                  skip: { FirstStartSession.skipSaved(machine.id); dismiss() })
                .sheet(item: $askAccount) { edit in
                    ChangeAccountDetailsSheet(machineName: current.name, userName: edit.name, blocked: edit.refused) { name, password in
                        guard FirstStartSession.changeSaved(machine.id, userName: name, password: password) else { return false }
                        dismiss()
                        c.start(current)
                        return true
                    }
                }
        } else {
            ContentUnavailableView("Setup Is Done", systemImage: "checkmark.circle")
        }
    }

    private var refused: Set<String> {
        guard let plan = current.firstStart, plan.steps.contains(where: { $0.id == FirstStartPlan.accountStep && $0.code == "account_refused" }) else { return [] }
        return [plan.userName]
    }

    private func tryAgain() {
        Machines.shared.clearIssue(of: machine.id)
        dismiss()
        c.start(current)
    }
}
