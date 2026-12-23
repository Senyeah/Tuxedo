// SPDX-License-Identifier: GPL-2.0-or-later
import Foundation

/// What the machine list may do or show before Face ID has passed (2-control-centre 3.1, principle 6). Pure.
enum ListAccess {
    enum Action: Equatable { case show, shutDown, forceStop }

    struct Facts: Equatable {
        /// The session holds this machine.
        var held = false
        /// Its gate is open now (Face ID passed for this session and no return asked again).
        var gateOpen = false
        /// The app's Face ID approval holds for this machine's rule (AppLock).
        var approved = false
        /// Tuxedo is in the background, where the app switcher takes its picture.
        var away = false
        /// The row is the Locked state: the cover is up.
        var locked = false
    }

    /// The saved picture shows only when THAT machine's gate rule allows it now.
    static func pictureAllowed(_ f: Facts) -> Bool {
        if f.away { return false }
        return f.held ? f.gateOpen : f.approved
    }

    /// The list asks for Face ID first when the gate would. A locked row has nothing but Unlock.
    static func needsFaceID(_ action: Action, _ f: Facts) -> Bool {
        switch action {
        case .show: return false // the session screen asks through the gate itself
        case .shutDown, .forceStop:
            if f.held, f.gateOpen { return false }
            return !f.approved
        }
    }

    /// The menu items a locked row offers.
    static func offered(_ action: Action, _ f: Facts) -> Bool {
        if f.locked { return action == .show }
        return true
    }
}
