// SPDX-License-Identifier: GPL-2.0-or-later
import SwiftUI

// REMOVE once nothing presents "Configure": the settings are the rows of MachinePage.
struct MachineSettingsView: View {
    let machine: VirtualMachine
    var body: some View { HardwarePage(id: machine.id) }
}
