// SPDX-License-Identifier: GPL-2.0-or-later
import Foundation

// The start screen (StartProgress): each path from the tap on Start to the picture.
@main
struct StartProgressTests {
    static var failures = 0

    static func check(_ what: String, _ ok: Bool) {
        if !ok {
            print("FAIL \(what)")
            failures += 1
        }
    }

    static func status(_ p: StartProgress) -> [StartProgress.Status] { p.rows.map(\.status) }

    static func main() {
        allQuick()
        vpnNeeded()
        pairingGone()
        helperFailure()
        bootFailure()
        cancels()
        restart()
        waits()
        noVPN()
        words()
        durations()
        if failures > 0 { exit(1) }
        print("start progress: ok")
    }

    static func allQuick() {
        var p = StartProgress(waitsForOther: false, vpn: true, now: 0)
        p.live(now: 0)
        check("quick: connect stages done", status(p) == [.done, .done, .running])
        check("quick: no time for a stage with no work", p.row(.vpn)?.took == nil && p.row(.allow)?.took == nil)
        p.session(nil, drew: false, error: nil, now: 1)
        check("quick: no session yet is not an end", !p.over)
        p.session(.starting, drew: false, error: nil, now: 1)
        p.session(.booting, drew: false, error: nil, now: 2)
        p.session(.running, drew: false, error: nil, now: 3)
        check("quick: not finished before the picture", !p.over)
        p.session(.running, drew: true, error: nil, now: 9)
        check("quick: finished", p.finished)
        check("quick: only the boot is timed", p.durations == [.boot: 9])
    }

    static func vpnNeeded() {
        var p = StartProgress(waitsForOther: false, vpn: true, opens: .localDevVPN, now: 0)
        check("vpn: the note comes first", p.note(p.rows[0], usual: 3, device: "iPhone") == "Opens LocalDevVPN, then comes back")
        p.connect(.checking, now: 0.1)
        p.connect(.connectingVPN(stalled: false), now: 1)
        check("vpn: connecting", status(p) == [.running, .waiting, .waiting] && p.failure == nil)
        p.connect(.startingHelper, now: 2)
        p.connect(.waitingHelper, now: 3)
        check("vpn: allowing", status(p) == [.done, .running, .waiting] && p.row(.vpn)?.took == 2)
        p.connect(.claimingRegion, now: 7)
        p.connect(.ready, now: 8)
        check("vpn: booting", status(p) == [.done, .done, .running] && p.row(.allow)?.took == 6)
        p.session(.running, drew: true, error: nil, now: 12)
        check("vpn: times", p.durations == [.vpn: 2, .allow: 6, .boot: 4])

        var stalled = StartProgress(waitsForOther: false, vpn: true, now: 0)
        stalled.connect(.connectingVPN(stalled: true), now: 20)
        check("stall: a warning at the first stage", status(stalled) == [.failed, .waiting, .waiting] && stalled.failure == .vpnStalled)
        check("stall: the actions", StartProgress.actions(.vpnStalled, builtIn: true) == [.openLocalDevVPN, .tryAgain, .cancelStart])
        check("stall: cancel stops the wait", stalled.cancelWay == .wait)
        stalled.connect(.startingHelper, now: 30)
        check("stall: it goes on", status(stalled) == [.done, .running, .waiting] && stalled.failure == nil)

        // The device allows Linux itself first, and only then needs the VPN.
        var own = StartProgress(waitsForOther: false, vpn: true, now: 0)
        own.connect(.claimingRegion, now: 1)
        own.connect(.connectingVPN(stalled: false), now: 2)
        check("own grant: back to the VPN", status(own) == [.running, .waiting, .waiting])
    }

    static func pairingGone() {
        var p = StartProgress(waitsForOther: false, vpn: true, now: 0)
        p.connect(.failed(.noPairing), now: 1)
        check("pairing: the second stage warns, the VPN was never tried", status(p) == [.waiting, .failed, .waiting])
        check("pairing: set up", StartProgress.actions(p.failure!, builtIn: true) == [.setUp, .tryAgain, .cancelStart])
        check("pairing refused: pair again", StartProgress.actions(.connect(.pairingRefused("reset")), builtIn: true) == [.pairAgain, .tryAgain, .cancelStart])
        check("vpn missing: get it", StartProgress.actions(.connect(.vpnMissing), builtIn: true) == [.getLocalDevVPN, .tryAgain, .cancelStart])
        var missing = StartProgress(waitsForOther: false, vpn: true, now: 0)
        missing.connect(.failed(.vpnMissing), now: 1)
        check("vpn missing: the first stage warns", status(missing) == [.failed, .waiting, .waiting])
    }

    static func helperFailure() {
        var p = StartProgress(waitsForOther: false, vpn: true, now: 0)
        p.connect(.startingHelper, now: 0)
        p.connect(.failed(.helperTimeout), now: 90)
        check("helper: the second stage warns", status(p) == [.done, .failed, .waiting] && !p.over)
        check("helper: VPN first", StartProgress.actions(p.failure!, builtIn: true).first == .openLocalDevVPN)
        check("helper: the reason", p.note(p.rows[1], usual: nil, device: "iPhone") == "The helper did not attach in 90 s.")
        check("no VPN method: try again", StartProgress.actions(.connect(.externalTimeout(.stikDebug)), builtIn: false) == [.tryAgain, .cancelStart])
        check("no retry offered: still try again", StartProgress.actions(.connect(.scriptMissing), builtIn: true) == [.tryAgain, .cancelStart])
    }

    static func bootFailure() {
        var p = StartProgress(waitsForOther: false, vpn: false, now: 0)
        p.live(now: 0)
        p.session(.starting, drew: false, error: nil, now: 0)
        p.session(.failed, drew: false, error: "No room", now: 1)
        check("boot: the last stage warns", status(p) == [.done, .failed] && p.failure == .boot("No room"))
        check("boot: cancel leaves", p.cancelWay == .leaveSession)
        check("boot: try again", StartProgress.actions(p.failure!, builtIn: true) == [.tryAgain, .cancelStart])
        p.session(.starting, drew: false, error: nil, now: 5)
        check("boot: restarted", status(p) == [.done, .running] && p.failure == nil && p.row(.boot)?.began == 5)
        p.session(.running, drew: true, error: nil, now: 9)
        check("boot: finished", p.finished && p.durations == [.boot: 4])
    }

    static func cancels() {
        var queued = StartProgress(waitsForOther: true, vpn: true, now: 0)
        check("cancel while waiting", queued.cancelWay == .wait)
        queued.otherStopped(now: 1)
        check("cancel while connecting", queued.cancelWay == .wait)
        queued.connect(.cancelled, now: 2)
        check("a cancelled connect ends it", queued.ended)

        var p = StartProgress(waitsForOther: false, vpn: true, now: 0)
        p.live(now: 0)
        check("cancel before the session", p.cancelWay == .leaveSession)
        p.session(.starting, drew: false, error: nil, now: 0)
        check("cancel while starting", p.cancelWay == .leaveSession)
        p.session(.booting, drew: false, error: nil, now: 1)
        check("cancel after boot asks", p.cancelWay == .forceStop)
        p.session(nil, drew: false, error: nil, now: 2)
        check("a session that went ends it", p.ended)

        var stopped = StartProgress(waitsForOther: false, vpn: false, now: 0)
        stopped.live(now: 0)
        stopped.session(.booting, drew: false, error: nil, now: 1)
        stopped.session(.stopped, drew: false, error: nil, now: 2)
        check("an engine that stopped ends it", stopped.ended && stopped.durations.isEmpty)
    }

    static func restart() {
        var p = StartProgress(waitsForOther: true, vpn: true, now: 0)
        // The old session of the same machine is still live, with its picture.
        p.session(.shuttingDown, drew: true, error: nil, now: 1)
        p.connect(.ready, now: 1)
        check("restart: the old session is not this start", status(p) == [.running, .waiting, .waiting, .waiting] && !p.over)
        p.otherStopped(now: 5)
        check("restart: shut down done", status(p) == [.done, .running, .waiting, .waiting] && p.row(.shutDown)?.took == 5)
        p.live(now: 5)
        p.session(.running, drew: true, error: nil, now: 9)
        check("restart: finished without the wait in the times", p.finished && p.durations == [.boot: 4])
    }

    static func waits() {
        var p = StartProgress(waitsForOther: true, vpn: false, now: 0)
        p.live(now: 2)
        check("waits: live does the rest", status(p) == [.done, .done, .running])
        check("waits: the title", p.title(.shutDown, system: "Debian", other: "Work") == "Shut down Work")
    }

    static func noVPN() {
        var p = StartProgress(waitsForOther: false, vpn: false, opens: .stikDebug, now: 0)
        check("no VPN: two stages", p.rows.map(\.stage) == [.allow, .boot])
        check("no VPN: the note", p.note(p.rows[0], usual: nil, device: "iPhone") == "Opens StikDebug, then comes back")
        p.connect(.connectingVPN(stalled: false), now: 1)
        check("no VPN: ignored", p.row(.vpn) == nil && status(p) == [.running, .waiting])
        p.connect(.failed(.externalMissing(.stikDebug)), now: 1)
        check("no VPN: the warning", status(p) == [.failed, .waiting])
    }

    static func words() {
        var p = StartProgress(waitsForOther: false, vpn: false, now: 0)
        p.live(now: 0)
        check("usual", p.note(p.rows[1], usual: 9.4, device: "iPad") == "Usually 9 s on this iPad")
        check("no usual, no line", p.note(p.rows[1], usual: nil, device: "iPad") == nil)
        check("title", p.title(.boot, system: "Debian", other: "") == "Start Debian")
        check("stall words", StartProgress.reason(.vpnStalled, device: "iPhone") == "It did not connect in 20 s. Another VPN can block it.")
        check("boot words", StartProgress.reason(.boot(""), device: "iPhone") == "The machine did not start.")
    }

    static func durations() {
        var d = StartDurations()
        d.add([.boot: 10])
        check("one is not usual", d.usual(.boot) == nil)
        d.add([.boot: 8])
        check("two", d.usual(.boot) == 9)
        for t in [1.0, 2, 3, 4, 50] { d.add([.boot: t]) }
        check("the last five", d.stages["boot"] == [1, 2, 3, 4, 50] && d.usual(.boot) == 3)
        let store = UserDefaults(suiteName: "tux.test.start-progress")!
        d.save(store)
        check("saved", StartDurations.load(store) == d)
        store.removePersistentDomain(forName: "tux.test.start-progress")
    }
}
