// SPDX-License-Identifier: GPL-2.0-or-later
import SwiftUI

/// The pages behind the rows of a machine's page. Their order is the order of the rows.
enum MachineRoute: String, Hashable, CaseIterable { case hardware, folders, network, screen, protection, additions }

/// Where a machine's page is: pushed from the list, or over the running picture.
enum MachinePageContext { case list, session }
