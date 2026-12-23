// SPDX-License-Identifier: GPL-2.0-or-later
import Foundation

// ListAccess: the picture, Shut Down and Force Stop from the list wait for Face ID by the machine's own rule.
@main
struct ListAccessTests {
    static var failures = 0
    static func check(_ what: String, _ ok: Bool) {
        if !ok { print("FAIL \(what)"); failures += 1 }
    }

    static func main() {
        typealias F = ListAccess.Facts
        // Nothing passed: no picture, Shut Down and Force Stop ask first, Show leaves the asking to the cover.
        var f = F()
        check("no picture before a pass", !ListAccess.pictureAllowed(f))
        check("shut down asks before a pass", ListAccess.needsFaceID(.shutDown, f))
        check("force stop asks before a pass", ListAccess.needsFaceID(.forceStop, f))
        check("show never asks in the list", !ListAccess.needsFaceID(.show, f))

        // The app's approval (by the machine's own rule, AppLock.holds) lets the machine show and stop.
        f.approved = true
        check("picture with the approval", ListAccess.pictureAllowed(f))
        check("shut down with the approval", !ListAccess.needsFaceID(.shutDown, f))
        f.away = true
        check("no picture in the background, for the app switcher", !ListAccess.pictureAllowed(f))
        (f.away, f.approved) = (false, false)

        // The held machine with its gate open may show and stop, whatever the rule.
        f.held = true; f.gateOpen = true
        check("held and open: picture", ListAccess.pictureAllowed(f))
        check("held and open, no approval: shut down", !ListAccess.needsFaceID(.shutDown, f))
        check("held and open: force stop", !ListAccess.needsFaceID(.forceStop, f))

        // Held and covered (a return asked again): nothing before the check.
        f.gateOpen = false
        check("held and covered: no picture", !ListAccess.pictureAllowed(f))
        check("held and covered, no approval: shut down asks", ListAccess.needsFaceID(.shutDown, f))
        f.approved = true
        check("held and covered, approved: no picture while covered", !ListAccess.pictureAllowed(f))

        // A locked row offers Unlock (show) only.
        var locked = F(); locked.locked = true
        check("locked offers show", ListAccess.offered(.show, locked))
        check("locked hides shut down", !ListAccess.offered(.shutDown, locked))
        check("locked hides force stop", !ListAccess.offered(.forceStop, locked))
        check("unlocked offers all", ListAccess.offered(.shutDown, F()) && ListAccess.offered(.forceStop, F()))

        if failures > 0 { print("list access: \(failures) failed"); exit(1) }
        print("list access: ok")
    }
}
