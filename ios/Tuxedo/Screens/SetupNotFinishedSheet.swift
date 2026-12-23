// SPDX-License-Identifier: GPL-2.0-or-later
import SwiftUI

/// A setup with no session, from the saved plan: Start runs the steps.
struct SavedSetup: View {
    let machine: VirtualMachine
    /// Called when the page has done its work, for a sheet to close.
    var done: () -> Void = {}
    @ObservedObject private var c = MachinesController.shared
    @State private var askAccount: AccountEdit?

    private var current: VirtualMachine { c.machine(machine.id) ?? machine }

    var body: some View {
        let missing = current.firstStart?.isOpen == true && !FirstBootSecret.exists(machine.id)
        if let data = SetupSheet.saved(plan: current.firstStart, machineName: current.name, passwordMissing: missing,
                                       reason: current.issue?.detail, device: Device.name) {
            SetupPage(content: SetupContent(title: data.headline, subtitle: data.summary, rows: data.rows, log: [], mode: .failed(data)),
                      actions: SetupActions(primary: { data.primary == .changeAccount ? change() : start() }, changeAccount: change,
                                            skip: { FirstStartSession.skipSaved(machine.id); done() }),
                      tryAgainLabel: FirstStartText.start)
                .sheet(item: $askAccount) { edit in
                    ChangeAccountDetailsSheet(machineName: current.name, userName: edit.name, blocked: edit.refused) { name, password in
                        guard FirstStartSession.changeSaved(machine.id, userName: name, password: password) else { return false }
                        done()
                        c.start(current)
                        return true
                    }
                }
        } else {
            Color.clear.onAppear { done() } // the plan closed meanwhile
        }
    }

    private func change() {
        Task {
            if await FirstStartAuth.unlock(current.name) { askAccount = AccountEdit(name: current.firstStart?.userName ?? "tux", refused: refused) }
        }
    }

    private var refused: Set<String> {
        guard let plan = current.firstStart, plan.steps.contains(where: { $0.id == FirstStartPlan.accountStep && $0.code == "account_refused" }) else { return [] }
        return [plan.userName]
    }

    private func start() {
        Machines.shared.clearIssue(of: machine.id)
        done()
        c.start(current)
    }
}

/// The same page opened from the machine list.
struct SavedSetupSheet: View {
    let machine: VirtualMachine
    @Environment(\.dismiss) private var dismiss

    var body: some View {
        NavigationStack {
            SavedSetup(machine: machine, done: { dismiss() })
                .navigationBarTitleDisplayMode(.inline)
                .toolbar { ToolbarItem(placement: .cancellationAction) { Button(FirstStartText.close) { dismiss() } } }
        }
    }
}
