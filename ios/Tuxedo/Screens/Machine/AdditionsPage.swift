// SPDX-License-Identifier: GPL-2.0-or-later
import SwiftUI

/// Versions, the CD and the way to the wizard. Never for a machine from before Tuxedo.
struct AdditionsPage: View {
    let id: UUID
    @ObservedObject private var c = MachinesController.shared
    @ObservedObject private var machines = Machines.shared
    @ObservedObject private var owner = SessionOwner.shared
    @ObservedObject private var additions = SessionOwner.shared.additions

    private var held: Bool { owner.core.machine == id }

    var body: some View {
        if let m = c.machine(id) {
            List { content(m) }
                .listStyle(.insetGrouped)
                .pageColumn()
                .pageTitle("Tuxedo Additions")
        }
    }

    @ViewBuilder private func content(_ m: VirtualMachine) -> some View {
        let live = held ? additions.state.report : nil
        let report = live ?? m.additionsReport
        if report?.caps.legacy == true || m.guestUser == nil {
            Section { Text(AdditionsText.legacyGuest).foregroundStyle(.secondary) }
        } else {
            let inserted = held && additions.inserted
            let running = held && owner.state == 1 && additions.running
            Section {
                LabeledContent("System", value: m.osName ?? "Linux")
                LabeledContent("Account", value: m.user)
            }
            Section {
                LabeledContent("In This App", value: additions.versions?.packages["tux-guest"] ?? (additions.hasMedia ? "Unknown" : "No media"))
                LabeledContent("In Linux", value: AdditionsPolicy.guestVersion(report?.caps) ?? (report == nil ? AdditionsText.noReport : AdditionsText.notInstalled))
                LabeledContent("CD", value: inserted ? "Inserted" : "Out")
                if AdditionsPolicy.updateAvailable(live?.caps, versions: additions.versions) {
                    Label("Linux has an older version", systemImage: "arrow.down.circle").foregroundStyle(.orange)
                }
                if !additions.hasMedia {
                    Text(AdditionsText.notInThisApp).foregroundStyle(.red)
                } else if held, let problem = additions.lastError ?? additions.state.badMedia {
                    Text(problem).foregroundStyle(.red)
                }
            } footer: {
                if report != nil && live == nil { Text("From the last report of an earlier session.") }
            }
            Section {
                Button(inserted ? AdditionsText.open : AdditionsText.insert) { open(m) }
                    .disabled(!running || !additions.hasMedia)
                if inserted && !additions.state.running {
                    Button(AdditionsText.ejectShort) { additions.eject() }
                        .accessibilityLabel(AdditionsText.eject)
                }
            } footer: {
                Text(running ? "Sets up the account, a desktop, applications and SSH." : "Start the machine to use Tuxedo Additions.")
            }
        }
    }

    private func open(_ m: VirtualMachine) {
        guard additions.insert() else { return } // does nothing when the CD is in
        AdditionsOpener.wizard(AdditionsWizardRequest(), for: m)
    }
}

@MainActor
enum AdditionsOpener {
    /// The wizard shows over the picture: from the list the screen comes back first.
    static func wizard(_ request: AdditionsWizardRequest, for m: VirtualMachine) {
        SessionOwner.shared.openWizard(request)
        if MachinesController.shared.running == nil { MachinesController.shared.show(m) }
    }
}
