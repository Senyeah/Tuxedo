// SPDX-License-Identifier: GPL-2.0-or-later
import Foundation

/// The three parts on the way to a desktop, and which one is next.
struct FirstRunPart: Equatable, Identifiable {
    enum State: Equatable { case done, now, later }

    var id: Int
    var title: String
    var detail: String
    var state: State
}

enum FirstRunModel {
    static func parts(allowed: Bool) -> [FirstRunPart] {
        [FirstRunPart(id: 1, title: "Enable JIT", detail: "Pairs in the Settings app and installs LocalDevVPN. Takes about 5 minutes once.",
                      state: allowed ? .done : .now),
         FirstRunPart(id: 2, title: "Create a machine", detail: "Sets the system, the account and the hardware.", state: allowed ? .now : .later),
         FirstRunPart(id: 3, title: "Start it", detail: "Terminal boots to a shell. KDE Plasma needs 15 minutes or more of apt installs.", state: .later)]
    }

    /// Linux can run here already, by the built-in helper or another way.
    static func allowed(_ mode: SetUpLinuxMode) -> Bool {
        switch mode {
        case .done, .otherMethod: return true
        case .steps, .notSupported: return false
        }
    }
}
