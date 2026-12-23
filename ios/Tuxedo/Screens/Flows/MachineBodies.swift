// SPDX-License-Identifier: GPL-2.0-or-later
import SwiftUI

/// What a machine's page shows while the machine installs.
struct MachineInstallBody: View {
    let machine: VirtualMachine
    var body: some View { EmptyView() }
}

/// What a machine's page shows while its first start runs, or stopped half way.
struct MachineSetupBody: View {
    let machine: VirtualMachine
    var body: some View { EmptyView() }
}
