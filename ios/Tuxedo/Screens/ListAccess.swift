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
        /// A Face ID check passed in this launch of the app.
        var passedThisLaunch = false
        /// The machine's own field. Missing: once for each launch.
        var rule: RequireFaceID?
        /// The row is the Locked state: the cover is up.
        var locked = false
    }

    private static func remembered(_ f: Facts) -> Bool { (f.rule?.once ?? true) && f.passedThisLaunch }

    /// The saved picture shows only when THAT machine's gate rule allows it now.
    static func pictureAllowed(_ f: Facts) -> Bool {
        if f.held { return f.gateOpen }
        return remembered(f)
    }

    /// The list asks for Face ID first when the gate would. A locked row has nothing but Unlock.
    static func needsFaceID(_ action: Action, _ f: Facts) -> Bool {
        switch action {
        case .show: return false // the session screen asks through the gate itself
        case .shutDown, .forceStop:
            if f.held, f.gateOpen { return false }
            return !remembered(f)
        }
    }

    /// The menu items a locked row offers.
    static func offered(_ action: Action, _ f: Facts) -> Bool {
        if f.locked { return action == .show }
        return true
    }
}
