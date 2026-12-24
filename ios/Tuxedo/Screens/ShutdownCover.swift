// SPDX-License-Identifier: GPL-2.0-or-later
import SwiftUI

/// Over the guest's picture from Shut Down until Linux is off: the desktop goes first and leaves a dead console.
struct ShutdownCover: View {
    let machine: VirtualMachine
    /// Force Stop was chosen: the engine ends in a moment.
    let stopping: Bool
    let close: () -> Void

    @ObservedObject private var c = MachinesController.shared
    @State private var confirmStop = false

    var body: some View {
        ZStack {
            Color.black
            TimelineView(.periodic(from: .now, by: 1)) { context in
                let overdue = !stopping && HomeLogic.overdue(since: c.shutdownSince, keptWaiting: c.keptWaitingAt, now: context.date,
                                                            wait: SessionMachine.shutdownWait)
                VStack(spacing: 18) {
                    if overdue {
                        VStack(spacing: 6) {
                            Text("Linux has not powered off.").font(.headline)
                            Text("Force Stop skips sync and unmount. Unsaved work is lost.").font(.subheadline).foregroundStyle(Desk.dim)
                        }
                        AdaptiveRow {
                            WideButton("Force Stop", kind: .destructive) { confirmStop = true }
                            WideButton("Keep Waiting", kind: .plain) { c.keepWaiting() }
                        }
                    } else {
                        ProgressView().tint(.white)
                        Text(title(context.date)).font(.headline).monospacedDigit()
                    }
                    Button("Machines", action: close).font(.body.weight(.semibold)).foregroundStyle(Desk.accentLight)
                }
                .multilineTextAlignment(.center)
                .frame(maxWidth: 390)
                .padding(24)
            }
        }
        .environment(\.colorScheme, .dark)
        .confirmationDialog(MachineText.forceStopTitle(machine.name), isPresented: $confirmStop, titleVisibility: .visible) {
            Button("Force Stop", role: .destructive) {
                c.guarded(.forceStop, machine) { c.forceStop(machine.id) } // the wallet's gate can be closed over this cover
            }
        } message: { Text(MachineText.forceStopMessage) }
    }

    private func title(_ now: Date) -> String {
        guard !stopping, let since = c.shutdownSince else { return "Shutting down" }
        return "Shutting down, \(SpanText.string(now.timeIntervalSince(since)))"
    }
}
