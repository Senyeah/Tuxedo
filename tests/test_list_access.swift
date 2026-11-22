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

        // Each launch: a pass in this launch lets every such machine show and stop.
        f.passedThisLaunch = true
        check("picture after a pass (each launch)", ListAccess.pictureAllowed(f))
        f.rule = .eachLaunch
        check("picture after a pass (explicit each launch)", ListAccess.pictureAllowed(f))
        check("shut down after a pass", !ListAccess.needsFaceID(.shutDown, f))

        // Every return: another machine's pass does not count.
        f.rule = .everyReturn
        check("every return: no picture from another's pass", !ListAccess.pictureAllowed(f))
        check("every return: shut down asks", ListAccess.needsFaceID(.shutDown, f))
        check("every return: force stop asks", ListAccess.needsFaceID(.forceStop, f))

        // The held machine with its gate open may show and stop, whatever the rule.
        f.held = true; f.gateOpen = true
        check("held and open: picture", ListAccess.pictureAllowed(f))
        check("held and open: shut down", !ListAccess.needsFaceID(.shutDown, f))
        check("held and open: force stop", !ListAccess.needsFaceID(.forceStop, f))

        // Held and covered (a return asked again): nothing before the check.
        f.gateOpen = false
        check("held and covered: no picture", !ListAccess.pictureAllowed(f))
        check("held and covered, every return: shut down asks", ListAccess.needsFaceID(.shutDown, f))
        f.rule = .eachLaunch
        check("held and covered, each launch, passed: no picture while covered", !ListAccess.pictureAllowed(f))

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
