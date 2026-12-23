// SPDX-License-Identifier: GPL-2.0-or-later
import Foundation

// AppApproval: one Face ID for the app, the time after it leaves the screen, and what ends it.
@main
struct AppApprovalTests {
    static var failures = 0
    static func check(_ what: String, _ ok: Bool) {
        if !ok { print("FAIL \(what)"); failures += 1 }
    }

    static func passed() -> AppApproval {
        var a = AppApproval()
        a.passed(a.ask())
        return a
    }

    static func main() {
        typealias G = AppApproval.Grace
        // A cold start
        var a = AppApproval()
        check("a new launch has no approval", !a.holds(at: 0, grace: .oneHour))
        let old = a.ask(), t = a.ask()
        check("an older check does not count", !a.passed(old) && !a.given)
        check("a pass opens every session and the vault", a.passed(t) && a.holds(at: 5, grace: .fiveMinutes) && a.holds(at: 5, grace: .immediately, eachReturn: true))
        check("no limit on the screen", a.deadline(grace: .fiveMinutes) == nil && a.holds(at: 1e9, grace: .oneMinute))
        check("a second answer to the same check changes nothing", a.passed(t) && a.given)

        // Away
        a.leave(at: 100)
        a.leave(at: 250) // the scene, the app and the device lock each say it
        check("the first leave starts the time", a.leftAt == 100 && a.deadline(grace: .fiveMinutes) == 400)
        check("it holds until the end", a.holds(at: 399.9, grace: .fiveMinutes) && !a.holds(at: 400, grace: .fiveMinutes))
        check("each choice", G.allCases.allSatisfy { g in g == .immediately ? !a.holds(at: 100, grace: g) : a.holds(at: 99 + Double(g.rawValue), grace: g) && !a.holds(at: 100 + Double(g.rawValue), grace: g) })
        check("the machine's own rule ends it at once", !a.holds(at: 100, grace: .oneHour, eachReturn: true))
        check("a clock that went back holds nothing", !a.holds(at: 99, grace: .oneHour))

        // Back in time
        a.comeBack(at: 399, grace: .fiveMinutes, deviceProtected: true)
        check("a return in time needs no check, and the time stops", a.given && a.leftAt == nil && a.holds(at: 1e6, grace: .fiveMinutes))
        check("the machine's own rule still asks after it", !a.holds(at: 400, grace: .fiveMinutes, eachReturn: true))
        a.passed(a.ask())
        check("a pass serves that rule too", a.holds(at: 401, grace: .fiveMinutes, eachReturn: true))
        a.leave(at: 500)
        check("the next leave starts a new time", a.deadline(grace: .oneMinute) == 560)

        // Back late, or in another state
        a.comeBack(at: 560, grace: .oneMinute, deviceProtected: true)
        check("a late return asks", !a.given && !a.holds(at: 560, grace: .oneHour))
        a.comeBack(at: 561, grace: .oneHour, deviceProtected: true)
        check("a second return does not bring it back", !a.given)
        a = passed()
        a.leave(at: 10)
        a.comeBack(at: 11, grace: .immediately, deviceProtected: true)
        check("Immediately asks at each return", !a.given)
        a = passed()
        a.leave(at: 10)
        a.comeBack(at: 11, grace: .fiveMinutes, deviceProtected: false)
        check("a passcode that went away ends it", !a.given)
        a = passed()
        a.comeBack(at: 11, grace: .fiveMinutes, deviceProtected: true)
        check("a return with no leave changes nothing", a.given && a.leftAt == nil)

        // Tuxedo leaves during the check
        a = AppApproval()
        let during = a.ask()
        a.leave(at: 20)
        check("an answer after a leave does not count", !a.passed(during) && !a.given && a.leftAt == nil)
        check("a leave with no approval starts no time", a.deadline(grace: .fiveMinutes) == nil)
        // A refusal is no call at all: an approval that holds stays, and none comes.
        a = passed()
        _ = a.ask()
        check("a check that did not pass takes nothing away", a.given)
        a.end()
        check("the end", a == { var b = a; b.end(); return b }() && !a.given && !a.leftSince)

        // The setting
        check("the default is 5 minutes", G.read(nil) == .fiveMinutes && G.standard.rawValue == 300)
        check("each saved value", G.allCases.allSatisfy { G.read($0.rawValue) == $0 })
        check("an unknown value is the strictest", G.read(7) == .immediately && G.read("300") == .immediately && G.read(-1) == .immediately)
        check("the list has Immediately, and rises", G.allCases.first == .immediately && G.allCases.map(\.rawValue) == G.allCases.map(\.rawValue).sorted())

        if failures > 0 { print("app approval: \(failures) failed"); exit(1) }
        print("app approval: ok")
    }
}
