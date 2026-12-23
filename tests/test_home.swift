// SPDX-License-Identifier: GPL-2.0-or-later
import Foundation

// The home screen's decisions (HomeLogic): the card's machine, its lines and the line about readiness.
@main
struct HomeTests {
    static var failures = 0

    static func check(_ what: String, _ ok: Bool) {
        if !ok {
            print("FAIL \(what)")
            failures += 1
        }
    }

    static func at(_ s: TimeInterval) -> Date { Date(timeIntervalSinceReferenceDate: s) }

    static func main() {
        hero()
        kinds()
        words()
        readiness()
        overdue()
        if failures > 0 { exit(1) }
        print("home: ok")
    }

    static func hero() {
        typealias C = HomeLogic.Candidate
        check("none", HomeLogic.hero([]) == nil)
        check("running wins", HomeLogic.hero([C(holdsSession: false, lastUsed: at(9)), C(holdsSession: true, lastUsed: nil)]) == 1)
        check("used last", HomeLogic.hero([C(holdsSession: false, lastUsed: nil), C(holdsSession: false, lastUsed: at(1)), C(holdsSession: false, lastUsed: at(5))]) == 2)
        check("never used: the first", HomeLogic.hero([C(holdsSession: false, lastUsed: nil), C(holdsSession: false, lastUsed: nil)]) == 0)
    }

    static func kinds() {
        check("running", HomeLogic.kind(.running, connecting: false) == .running)
        check("first start runs", HomeLogic.kind(.settingUp, connecting: false) == .running)
        check("booting", HomeLogic.kind(.starting, connecting: false) == .running)
        check("connecting has Cancel", HomeLogic.kind(.starting, connecting: true) == .plain)
        check("shutting", HomeLogic.kind(.shuttingDown(overdue: true), connecting: false) == .shuttingDown)
        check("locked", HomeLogic.kind(.locked, connecting: false) == .locked)
        check("stopped", HomeLogic.kind(.stoppedUnexpectedly, connecting: false) == .stopped)
        check("off", HomeLogic.kind(.off(lastUsed: nil), connecting: false) == .plain)
        check("installing", HomeLogic.kind(.downloading(percent: 3), connecting: false) == .plain)
    }

    static func words() {
        check("system", HomeLogic.systemWord("Debian 13 desktop") == "Debian")
        check("system, two words", HomeLogic.systemWord("Test Linux") == "Test Linux")
        check("system, unknown", HomeLogic.systemWord(nil) == "Linux")
        check("desktop", HomeLogic.desktopName(.plasma) == "KDE Plasma" && HomeLogic.desktopName(FirstStartPlan.Desktop.none) == nil && HomeLogic.desktopName(nil) == nil)
        var calendar = Calendar(identifier: .gregorian)
        calendar.timeZone = TimeZone(identifier: "UTC")!
        let now = at(10 * 86400 + 3600)
        check("today", HomeLogic.used(at(10 * 86400), now: now, calendar: calendar) == "used today")
        check("yesterday", HomeLogic.used(at(9 * 86400), now: now, calendar: calendar) == "used yesterday")
        check("older", HomeLogic.used(at(86400), now: now, calendar: calendar).hasPrefix("used "))
        check("never", HomeLogic.used(nil, now: now, calendar: calendar) == "never started")
        check("stopped today", HomeLogic.stoppedLine(at(10 * 86400), now: now, calendar: calendar).hasPrefix("Stopped by itself at "))
        check("stopped before", HomeLogic.stoppedLine(at(0), now: now, calendar: calendar).hasPrefix("Stopped by itself on "))
        check("stopped, no time", HomeLogic.stoppedLine(nil, now: now) == "Stopped by itself")
        var run = LastRun(cause: .memory, started: at(0), ended: at(1), usedMB: 1, freeMB: 1, heat: 0)
        check("memory", HomeLogic.cause(run) == "Tuxedo was close to its memory limit.")
        run.cause = .tuxedoClosed
        check("closed", HomeLogic.cause(run) == "Linux stopped when Tuxedo closed.")
        run.cause = .engine
        run.detail = "guest panic\nmore"
        check("engine words", HomeLogic.cause(run) == "guest panic")
        run.cause = .asked
        check("asked: nothing", HomeLogic.cause(run) == nil)
    }

    static func readiness() {
        var f = HomeLogic.VPNFacts(builtIn: true, paired: true, launchReady: false, installed: true, connected: nil)
        check("unknown", HomeLogic.readiness(f) == nil)
        f.connected = true
        check("connected", HomeLogic.readiness(f)?.text == "LocalDevVPN is connected, so Start is quick.")
        f.connected = false
        check("needs a connect", HomeLogic.readiness(f)?.text == "Start opens LocalDevVPN.")
        f.launchReady = true
        check("allowed already: nothing to say", HomeLogic.readiness(f) == nil)
        f = HomeLogic.VPNFacts(builtIn: false, paired: true, launchReady: false, installed: true, connected: true)
        check("another method", HomeLogic.readiness(f) == nil)
        f = HomeLogic.VPNFacts(builtIn: true, paired: false, launchReady: false, installed: true, connected: true)
        check("not paired", HomeLogic.readiness(f) == nil)
    }

    static func overdue() {
        check("not asked", !HomeLogic.overdue(since: nil, keptWaiting: nil, now: at(100), wait: 30))
        check("early", !HomeLogic.overdue(since: at(0), keptWaiting: nil, now: at(29), wait: 30))
        check("late", HomeLogic.overdue(since: at(0), keptWaiting: nil, now: at(30), wait: 30))
        check("kept waiting", !HomeLogic.overdue(since: at(0), keptWaiting: at(31), now: at(50), wait: 30))
        check("late again", HomeLogic.overdue(since: at(0), keptWaiting: at(31), now: at(61), wait: 30))
        check("an old Keep Waiting does not count", HomeLogic.overdue(since: at(100), keptWaiting: at(31), now: at(130), wait: 30))
    }
}
