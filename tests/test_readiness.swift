// SPDX-License-Identifier: GPL-2.0-or-later
import Foundation

@main
struct ReadinessTests {
    nonisolated(unsafe) static var failures = 0
    nonisolated(unsafe) static var checks = 0

    static func expect(_ ok: Bool, _ message: @autoclosure () -> String, line: Int = #line) {
        checks += 1
        if !ok { failures += 1; print("FAIL line \(line): \(message())") }
    }

    static func eq<T: Equatable>(_ a: T, _ b: T, _ message: String = "", line: Int = #line) {
        expect(a == b, "\(message) got \(a), want \(b)", line: line)
    }

    // A phone with the built-in helper, paired, LocalDevVPN installed and connected.
    static func facts(paired: Bool = true, checked: Bool = false, vpnInstalled: Bool = true, vpnConnected: Bool = true,
                      ready: Bool = false, method: ConnectMethod = .builtIn, own: Bool = false,
                      network: NetworkSituation = .wifi, debuggedOnly: Bool = false) -> ReadinessFacts {
        var f = ReadinessFacts()
        f.hasPairing = paired; f.checked = checked; f.vpnInstalled = vpnInstalled; f.vpnConnected = vpnConnected
        f.launchReady = ready || debuggedOnly; f.regionHeld = ready; f.method = method; f.canGrantOwnJIT = own; f.network = network
        return f
    }

    // The two stall timers (helperStart, prepareStall) follow every request; the older checks look past them, `stalls` looks at them.
    static func isStall(_ e: ReadinessEffect) -> Bool {
        switch e {
        case .startTimer(let t, _), .cancelTimer(let t): return t == .helperStart || t == .prepareStall || t == .prepareNotice
        default: return false
        }
    }

    @discardableResult
    static func send(_ m: inout ReadinessMachine, _ e: ReadinessEvent) -> [ReadinessEffect] { m.handle(e).filter { !isStall($0) } }

    @discardableResult
    static func sendRaw(_ m: inout ReadinessMachine, _ e: ReadinessEvent) -> [ReadinessEffect] { m.handle(e) }

    static let timeoutText = "Timed out connecting to 10.7.0.1:49152"
    static let resetText = "connection reset by peer"
    static func quiet(_ effects: [ReadinessEffect], _ message: String, line: Int = #line) {
        for bad in [ReadinessEffect.openLocalDevVPN, .prepare, .claimRegion, .startPairing] {
            expect(!effects.contains(bad), "\(message): unexpected \(bad)", line: line)
        }
        for e in effects { if case .enableHelper = e { expect(false, "\(message): unexpected enableHelper", line: line) } }
    }

    static func main() {
        stepOrder()
        killAndReturn()
        retryCounts()
        cancelBeforeAttach()
        cancelAfterAttach()
        lateAttachAfterCancel()
        alreadyReady()
        silentCheck()
        wrongOrder()
        otherMethods()
        ownGrant()
        vpnAndSetupDetails()
        resetAndPairAgain()
        pairingKinds()
        reviewFindings()
        stallLimits()
        prepareRequests()
        helperJoin()
        timerExits()
        deferredConnect()
        reopen()
        distrust()
        print("readiness: \(checks - failures) of \(checks) checks passed")
        if failures > 0 { exit(1) }
    }

    // MARK: Set Up Linux

    static func stepOrder() {
        var m = ReadinessMachine(facts: facts(paired: false, vpnInstalled: false, vpnConnected: false))
        quiet(send(&m, .setupOpened), "opening the page starts nothing before pairing")
        for s in SetupStep.allCases { eq(m.state(of: s), .waiting, "fresh \(s)") }

        eq(send(&m, .startPairing), [.startPairing], "Start Pairing")
        eq(m.state(of: .allowPairing), .working)
        eq(send(&m, .startPairing), [], "a second tap does nothing")
        eq(send(&m, .pairingFinished), [.persistChecked(false), .persistDistrusted(false)], "pairing saves, the old check no longer counts")
        eq(m.state(of: .allowPairing), .done)
        eq(m.state(of: .getVPN), .waiting, "VPN not installed")

        var f = m.facts; f.vpnInstalled = true
        send(&m, .facts(f))
        eq(m.state(of: .getVPN), .done, "installed counts as done")
        eq(m.state(of: .check), .waiting)

        eq(send(&m, .runCheck(connectVPN: true)),
           [.openLocalDevVPN, .pollVPN(true), .startTimer(.vpnConnect, seconds: 60)], "Connect LocalDevVPN")
        eq(m.state(of: .check), .working)
        send(&m, .appLeft)
        f.vpnConnected = true
        quiet(send(&m, .facts(f)), "connected seen while the app is away waits for the return")
        eq(send(&m, .appActive), [.pollVPN(false), .cancelTimer(.vpnConnect), .prepare], "the return starts the check")

        let afterCheck = send(&m, .prepareDone(.passed))
        eq(afterCheck, [.persistChecked(true), .enableHelper(attempt: 1)], "check passed, the test starts by itself")
        eq(m.state(of: .check), .done)
        eq(m.state(of: .test), .working)
        eq(send(&m, .helperStarted), [.watchAttach(seconds: 90)])
        eq(send(&m, .debuggerSeen), [.stopWatch, .cancelTimer(.retry), .claimRegion])
        send(&m, .regionResult(held: true, failure: nil))
        eq(m.state(of: .test), .done)
        expect(m.setupComplete, "all four done")
    }

    static func killAndReturn() {
        // Killed during step 1: nothing on disk.
        var m = ReadinessMachine(facts: facts(paired: false, vpnConnected: false))
        send(&m, .setupOpened); send(&m, .startPairing)
        m = ReadinessMachine(facts: facts(paired: false, vpnConnected: false))
        send(&m, .setupOpened)
        eq(m.state(of: .allowPairing), .waiting, "kill in step 1 before the file: again")

        // Killed in step 1 after the file was written: step 1 is done on return, the check was never saved.
        m = ReadinessMachine(facts: facts(paired: true, checked: false, vpnConnected: false))
        quiet(send(&m, .setupOpened), "return with a file, VPN off: waits for the button")
        eq(m.state(of: .allowPairing), .done)
        eq(m.state(of: .check), .waiting)

        // Killed in step 2 or 3 (check never saved), VPN connected on return: the check runs again by itself.
        m = ReadinessMachine(facts: facts(paired: true, checked: false, vpnConnected: true))
        eq(send(&m, .setupOpened), [.pollSetupFacts(true), .prepare], "kill in step 3: runs again")
        eq(m.state(of: .check), .working)

        // Killed in step 4: the check is saved, the attach is measured again.
        m = ReadinessMachine(facts: facts(paired: true, checked: true))
        eq(send(&m, .setupOpened), [.pollSetupFacts(true), .enableHelper(attempt: 1)], "kill in step 4: attach again")
        eq(m.state(of: .check), .done)
        eq(m.state(of: .test), .working)

        // Killed after everything: the launch has no JIT yet, so step 4 is not done until measured again.
        m = ReadinessMachine(facts: facts(paired: true, checked: true, ready: false))
        send(&m, .setupOpened)
        expect(!m.setupComplete, "a new launch is not complete before the attach")

        // The process returns already holding the region (debugger attached before the page): nothing to do.
        m = ReadinessMachine(facts: facts(paired: true, checked: true, ready: true))
        quiet(send(&m, .setupOpened), "ready launch")
        expect(m.setupComplete, "ready launch is complete")

        // Page closed: facts keep coming and start nothing.
        m = ReadinessMachine(facts: facts(paired: true, checked: true))
        quiet(send(&m, .facts(facts(paired: true, checked: true))), "closed page starts nothing")
    }

    // MARK: Connect at Start

    static func startMachine(_ f: ReadinessFacts) -> (ReadinessMachine, [ReadinessEffect]) {
        var m = ReadinessMachine(facts: f)
        let e = send(&m, .beginConnect(ConnectOptions()))
        return (m, e)
    }

    static func retryCounts() {
        // Helper never attaches: two Try Agains, then the reset is offered.
        var (m, e) = startMachine(facts())
        eq(e, [.enableHelper(attempt: 1)])
        send(&m, .helperStarted)
        eq(send(&m, .attachTimeout), [.stopWatch, .pollVPN(false), .cancelTimer(.vpnReturn), .cancelTimer(.retry)])
        eq(m.connect, .failed(.helperTimeout))
        eq(m.tries, 0)
        eq(send(&m, .retryConnect), [.prepare], "Try Again with no saved check runs the check first")
        eq(m.tries, 1)
        eq(send(&m, .prepareDone(.passed)), [.persistChecked(true), .enableHelper(attempt: 1)], "then the attach")
        send(&m, .helperStarted); send(&m, .attachTimeout)
        expect(!m.showsResetSupport, "reset not offered after one try")
        eq(send(&m, .retryConnect), [.enableHelper(attempt: 1)], "check saved: attach at once")
        eq(m.tries, 2)
        send(&m, .helperStarted); send(&m, .attachTimeout)
        expect(m.showsResetSupport, "reset offered after two tries")
        send(&m, .retryConnect)
        eq(m.tries, 3)
        eq(send(&m, .retryConnect), [], "Try Again while it works does nothing")
        eq(m.tries, 3)

        // Cellular: two automatic retries, 4 s apart, then it gives up.
        (m, e) = startMachine(facts(checked: true, network: .cellularOnly))
        send(&m, .helperStarted)
        eq(send(&m, .helperReply(success: false, message: timeoutText)), [.stopWatch, .startTimer(.retry, seconds: 4)])
        eq(m.connect, .retrying(next: 2))
        eq(send(&m, .timerFired(.retry)), [.enableHelper(attempt: 2)])
        send(&m, .helperStarted)
        eq(send(&m, .helperReply(success: false, message: timeoutText)), [.stopWatch, .startTimer(.retry, seconds: 4)])
        eq(m.connect, .retrying(next: 3))
        eq(send(&m, .timerFired(.retry)), [.enableHelper(attempt: 3)])
        send(&m, .helperStarted)
        send(&m, .helperReply(success: false, message: timeoutText))
        eq(m.connect, .failed(.cellularOnly(timeoutText)), "third attempt gives up")
        eq(m.tries, 0, "automatic attempts are not Try Again taps")

        // Wi-Fi: no automatic retry.
        (m, e) = startMachine(facts(checked: true))
        send(&m, .helperStarted)
        send(&m, .helperReply(success: false, message: timeoutText))
        eq(m.connect, .failed(.unreachable(timeoutText)))
        // Pairing refused.
        (m, e) = startMachine(facts(checked: true))
        send(&m, .helperStarted)
        send(&m, .helperReply(success: false, message: resetText))
        eq(m.connect, .failed(.pairingRefused(resetText)))
        eq(ConnectFailure.pairingRefused("").actions, [.pairAgain, .cancelStart])

        // The check before a retry also retries on cellular, and gives up on the third try.
        (m, e) = startMachine(facts(checked: false, network: .cellularOnly))
        send(&m, .helperStarted)
        send(&m, .helperReply(success: false, message: "some other error"))
        eq(m.connect, .failed(.other("some other error")))
        eq(send(&m, .retryConnect), [.prepare])
        eq(send(&m, .prepareDone(.failed(timeoutText))), [.startTimer(.retry, seconds: 4)])
        eq(send(&m, .timerFired(.retry)), [.prepare], "check tried again")
        send(&m, .prepareDone(.failed(timeoutText)))
        send(&m, .timerFired(.retry))
        let last = send(&m, .prepareDone(.failed(timeoutText)))
        expect(!last.contains(.startTimer(.retry, seconds: 4)), "no fourth try")
        eq(m.connect, .failed(.cellularOnly(timeoutText)), "the check failure is the end")
    }

    static func cancelBeforeAttach() {
        // LocalDevVPN is opened; the person cancels before anything was sent to the helper.
        var (m, e) = startMachine(facts(vpnConnected: false))
        eq(e, [.openLocalDevVPN, .pollVPN(true), .startTimer(.vpnReturn, seconds: 20)])
        eq(m.connect, .connectingVPN(stalled: false))
        eq(send(&m, .timerFired(.vpnReturn)), [])
        eq(m.connect, .connectingVPN(stalled: true), "20 s without a return")
        eq(send(&m, .cancelConnect), [.stopWatch, .pollVPN(false), .cancelTimer(.vpnReturn), .cancelTimer(.retry)])
        eq(m.connect, .cancelled)
        expect(!m.attachSent, "nothing was sent")
        // The events that would have gone on must now do nothing.
        send(&m, .appLeft)
        quiet(send(&m, .appActive), "return after cancel")
        var f = facts(vpnConnected: true)
        quiet(send(&m, .facts(f)), "VPN connected after cancel")
        quiet(send(&m, .timerFired(.vpnReturn)), "timer after cancel")
        quiet(send(&m, .timerFired(.retry)), "retry timer after cancel")
        eq(m.connect, .cancelled)
        expect(!m.launchReady, "cancelled before attach: nothing ready")

        // Cancel right after the request left: nothing more runs.
        (m, e) = startMachine(facts(checked: false))
        send(&m, .cancelConnect)
        eq(m.connect, .cancelled)
        f = facts()
        quiet(send(&m, .facts(f)), "facts after cancel")

        // Cancel with nothing running is a no-op.
        var idle = ReadinessMachine(facts: facts())
        eq(send(&idle, .cancelConnect), [])
        eq(idle.connect, .idle)

        // A cancel between connectRequested and beginConnect cancels the begin.
        var early = ReadinessMachine(facts: facts())
        send(&early, .connectRequested)
        send(&early, .cancelConnect)
        eq(send(&early, .beginConnect(ConnectOptions())), [], "begin after an early cancel does nothing")
        eq(early.connect, .cancelled)
        eq(early.connectPending, false)
        // The next connect is not affected.
        send(&early, .connectRequested)
        expect(!send(&early, .beginConnect(ConnectOptions())).isEmpty, "a later begin runs")
        expect(early.connect.isActive, "and is active")
    }

    static func cancelAfterAttach() {
        var (m, e) = startMachine(facts(checked: true))
        eq(e, [.enableHelper(attempt: 1)])
        expect(m.attachSent, "request left")
        send(&m, .helperStarted)
        eq(send(&m, .cancelConnect), [.stopWatch, .pollVPN(false), .cancelTimer(.vpnReturn), .cancelTimer(.retry)])
        eq(m.connect, .cancelled)
        expect(m.attachSent, "a cancel cannot take the request back")
        // The helper's own failure and the 90 s mark after cancel do not turn it into a failure.
        send(&m, .helperReply(success: false, message: timeoutText))
        eq(m.connect, .cancelled, "late helper failure")
        send(&m, .attachTimeout)
        eq(m.connect, .cancelled, "late timeout")
        eq(send(&m, .retryConnect), [.enableHelper(attempt: 1)], "Start again after the first request answered")
        eq(m.tries, 1)

        // Cancel during the retry wait: the timer must not start another helper.
        (m, e) = startMachine(facts(checked: true, network: .cellularOnly))
        send(&m, .helperStarted)
        send(&m, .helperReply(success: false, message: timeoutText))
        eq(m.connect, .retrying(next: 2))
        send(&m, .cancelConnect)
        quiet(send(&m, .timerFired(.retry)), "retry timer after cancel")

        // Cancel during the claim: the claim still finishes and counts.
        (m, e) = startMachine(facts(checked: true))
        send(&m, .helperStarted); send(&m, .debuggerSeen)
        eq(m.connect, .claimingRegion)
        send(&m, .cancelConnect)
        eq(m.connect, .cancelled)
        send(&m, .regionResult(held: true, failure: nil))
        expect(m.launchReady, "claim in flight at cancel still makes the launch ready")
    }

    static func lateAttachAfterCancel() {
        // Cancel after the helper was started; the helper attaches later.
        var (m, _) = startMachine(facts(checked: true))
        send(&m, .helperStarted)
        send(&m, .cancelConnect)
        eq(send(&m, .debuggerSeen), [.claimRegion], "late attach claims the region")
        eq(send(&m, .debuggerSeen), [], "one claim for one attach")
        eq(m.connect, .cancelled, "the cover stays cancelled")
        send(&m, .regionResult(held: true, failure: nil))
        expect(m.launchReady, "late attach made the launch ready")
        eq(m.connect, .cancelled)
        // The next Start adds nothing.
        eq(send(&m, .beginConnect(ConnectOptions())), [], "next Start has nothing to wait for")
        eq(m.connect, .ready)

        // Someone else attaches after a cancel that happened before anything was sent (StikDebug opened by hand).
        (m, _) = startMachine(facts(vpnConnected: false))
        send(&m, .cancelConnect)
        expect(!m.attachSent, "before the request")
        eq(send(&m, .debuggerSeen), [.claimRegion])
        send(&m, .regionResult(held: true, failure: nil))
        expect(m.launchReady, "attach after an early cancel counts too")

        // A failed attempt followed by a late attach becomes ready.
        (m, _) = startMachine(facts(checked: true))
        send(&m, .helperStarted); send(&m, .attachTimeout)
        eq(m.connect, .failed(.helperTimeout))
        eq(send(&m, .debuggerSeen), [.claimRegion])
        send(&m, .regionResult(held: true, failure: nil))
        eq(m.connect, .ready, "a late attach after the 90 s clears the failure")
    }

    static func alreadyReady() {
        var m = ReadinessMachine(facts: facts(ready: true))
        eq(m.facts.silentCheck, .ready)
        eq(send(&m, .beginConnect(ConnectOptions())), [], "ready launch adds nothing")
        eq(m.connect, .ready)
        eq(send(&m, .beginConnect(ConnectOptions())), [], "again")
        // No pairing and no VPN do not matter once the launch is ready.
        m = ReadinessMachine(facts: facts(paired: false, vpnInstalled: false, vpnConnected: false, ready: true))
        eq(send(&m, .beginConnect(ConnectOptions())), [])
        eq(m.connect, .ready)
        // Ready after the first Start: the second adds nothing.
        var (n, _) = startMachine(facts(checked: true))
        send(&n, .helperStarted); send(&n, .debuggerSeen)
        send(&n, .regionResult(held: true, failure: nil))
        eq(n.connect, .ready)
        eq(send(&n, .beginConnect(ConnectOptions())), [], "second Start in the launch")
    }

    static func silentCheck() {
        eq(facts(paired: false).silentCheck, .needsSetup, "no pairing file")
        eq(facts(paired: true).silentCheck, .unknown, "pairing file but not attached")
        eq(facts(ready: true).silentCheck, .ready)
        eq(facts(paired: false, ready: true).silentCheck, .ready, "ready wins")
        eq(facts(paired: false, method: .stikDebug).silentCheck, .unknown, "StikDebug needs no pairing")
        eq(facts(paired: false, method: .trollStore).silentCheck, .unknown)
        eq(facts(paired: false, own: true).silentCheck, .unknown, "a device that grants itself needs no pairing")
        // Begin with no pairing file gives NeedsSetup and runs nothing.
        let (m, e) = startMachine(facts(paired: false))
        eq(m.connect, .failed(.noPairing))
        quiet(e, "no pairing")
        eq(ConnectFailure.noPairing.actions, [.setUp, .cancelStart])
        // Set Up Linux with no file: step 1 waits.
        var s = ReadinessMachine(facts: facts(paired: false))
        eq(s.state(of: .allowPairing), .waiting)
        quiet(send(&s, .setupOpened), "no file")
        // The silent check has no side effect: same facts, same answer, machine unchanged.
        let before = ReadinessMachine(facts: facts(paired: true))
        _ = before.facts.silentCheck
        eq(before, ReadinessMachine(facts: facts(paired: true)))
    }

    static func wrongOrder() {
        // Helper failure after the debugger was seen.
        var (m, _) = startMachine(facts(checked: true))
        send(&m, .helperStarted); send(&m, .debuggerSeen)
        send(&m, .helperReply(success: false, message: timeoutText))
        eq(m.connect, .claimingRegion, "a failure after the attach is ignored")
        send(&m, .attachTimeout)
        eq(m.connect, .claimingRegion, "timeout after the attach is ignored")
        send(&m, .regionResult(held: true, failure: nil))
        eq(m.connect, .ready)
        send(&m, .helperReply(success: false, message: timeoutText))
        eq(m.connect, .ready, "failure after ready")
        // A helper reply that says success must not end the wait: the debugger watch decides.
        (m, _) = startMachine(facts(checked: true))
        send(&m, .helperStarted)
        send(&m, .helperReply(success: true, message: "detached"))
        eq(m.connect, .waitingHelper)
        // A second begin while it works starts no second helper.
        eq(send(&m, .beginConnect(ConnectOptions())), [], "no second helper")
        // Events with nothing running.
        var idle = ReadinessMachine(facts: facts())
        for e in [ReadinessEvent.helperStarted, .attachTimeout, .appActive, .timerFired(.retry), .timerFired(.vpnReturn),
                  .helperReply(success: false, message: timeoutText), .externalRequested(.stikDebug), .cancelConnect] {
            eq(send(&idle, e), [], "idle: \(e)")
        }
        eq(idle.connect, .idle)
        // Region result: refused with a reason fails; refused with none is the MAP_JIT case and counts.
        (m, _) = startMachine(facts(checked: true))
        send(&m, .helperStarted); send(&m, .debuggerSeen)
        send(&m, .regionResult(held: false, failure: "no executable memory"))
        eq(m.connect, .failed(.regionNotHeld("no executable memory")))
        (m, _) = startMachine(facts(checked: true))
        send(&m, .helperStarted); send(&m, .debuggerSeen)
        send(&m, .regionResult(held: false, failure: nil))
        eq(m.connect, .failed(.regionNotHeld(nil)), "a claim that did nothing is not ready")
        expect(!m.launchReady, "not ready")
        // The check passes after the cancel: the flag is saved, no attach follows.
        (m, _) = startMachine(facts(checked: false))
        send(&m, .helperStarted)
        send(&m, .helperReply(success: false, message: "x"))
        send(&m, .retryConnect)
        send(&m, .cancelConnect)
        let late = send(&m, .prepareDone(.passed))
        eq(late, [.persistChecked(true)], "late check result is kept and does nothing else")
        expect(m.facts.checked, "flag kept")
        // Attach seen while LocalDevVPN is still being waited for (debugger came from elsewhere).
        (m, _) = startMachine(facts(vpnConnected: false))
        eq(send(&m, .debuggerSeen), [.claimRegion])
        send(&m, .regionResult(held: true, failure: nil))
        eq(m.connect, .ready, "attached while waiting for the VPN")
        quiet(send(&m, .appActive), "return after ready")
        // A facts refresh may not take readiness back.
        send(&m, .facts(facts(ready: false)))
        expect(m.launchReady, "readiness is kept for the launch")
        // Region claimed at launch.
        var l = ReadinessMachine(facts: facts(own: true))
        eq(send(&l, .launchClaim), [.claimRegion])
        eq(send(&l, .launchClaim), [], "once")
        send(&l, .regionResult(held: true, failure: nil))
        expect(l.launchReady, "launch claim")
        eq(send(&l, .beginConnect(ConnectOptions())), [])
        // One claim per attach signal while idle.
        l = ReadinessMachine(facts: facts())
        eq(send(&l, .debuggerSeen), [.claimRegion])
        eq(send(&l, .debuggerSeen), [], "no spin")
    }

    static func otherMethods() {
        var (m, e) = startMachine(facts(method: .stikDebug))
        eq(e, [.requestExternal(.stikDebug)])
        eq(send(&m, .externalRequested(.stikDebug)), [.watchAttach(seconds: 60)])
        eq(m.connect, .waitingExternal(.stikDebug))
        send(&m, .attachTimeout)
        eq(m.connect, .failed(.externalTimeout(.stikDebug)), "60 s")
        // StikDebug missing falls back to TrollStore, which the runner reports as externalRequested(.trollStore).
        (m, _) = startMachine(facts(method: .stikDebug))
        send(&m, .externalRequested(.trollStore))
        eq(m.connect, .waitingExternal(.trollStore))
        send(&m, .debuggerSeen)
        eq(m.connect, .claimingRegion)
        (m, _) = startMachine(facts(method: .stikDebug))
        send(&m, .externalMissing(.stikDebug))
        eq(m.connect, .failed(.externalMissing(.stikDebug)))
        (m, e) = startMachine(facts(method: .trollStore))
        eq(e, [.requestExternal(.trollStore)])
        (m, e) = startMachine(facts(method: .jailbreak))
        eq(m.connect, .failed(.jailbreakNotAllowed))
        (m, e) = startMachine(facts(ready: true, method: .jailbreak))
        eq(m.connect, .ready, "jailbreak that allowed JIT")
        // Helper not available here.
        var f = facts(); f.helperUnavailable = "Built-in JIT needs iOS 26 or later."
        (m, e) = startMachine(f)
        eq(m.connect, .failed(.helperUnavailable("Built-in JIT needs iOS 26 or later.")))
        quiet(e, "helper unavailable")
    }

    static func ownGrant() {
        // Simulator, or iOS before 26: the device makes the region itself, no helper.
        var (m, e) = startMachine(facts(paired: false, own: true))
        eq(e, [.claimRegion])
        eq(send(&m, .regionResult(held: true, failure: nil)), [.stopWatch, .pollVPN(false), .cancelTimer(.vpnReturn), .cancelTimer(.retry)])
        eq(m.connect, .ready)
        // Refused: go on with the method, once only.
        (m, e) = startMachine(facts(method: .trollStore, own: true))
        send(&m, .regionResult(held: false, failure: nil))
        eq(m.connect, .startingHelper, "own grant refused, TrollStore next")
        send(&m, .cancelConnect)
        eq(send(&m, .retryConnect), [.requestExternal(.trollStore)], "own grant is not tried twice")
    }

    static func vpnAndSetupDetails() {
        // VPN not installed at Start.
        var (m, e) = startMachine(facts(vpnInstalled: false, vpnConnected: false))
        eq(m.connect, .failed(.vpnMissing))
        quiet(e, "vpn missing")
        // But the walkthrough never gated on it.
        m = ReadinessMachine(facts: facts(vpnInstalled: false, vpnConnected: false))
        eq(send(&m, .beginConnect(ConnectOptions(origin: .walkthrough, connectVPN: false, method: .builtIn))), [.enableHelper(attempt: 1)])
        // Return from LocalDevVPN goes on with the helper, connected or not.
        (m, e) = startMachine(facts(vpnConnected: false))
        send(&m, .appLeft)
        eq(send(&m, .appActive), [.pollVPN(false), .cancelTimer(.vpnReturn), .enableHelper(attempt: 1)])
        // Connected seen in the foreground (it came up before the app left) goes on at once.
        (m, e) = startMachine(facts(vpnConnected: false))
        eq(send(&m, .facts(facts(vpnConnected: true))), [.pollVPN(false), .cancelTimer(.vpnReturn), .enableHelper(attempt: 1)])
        // A return that did not happen stays waiting after the 20 s line.
        (m, e) = startMachine(facts(vpnConnected: false))
        send(&m, .timerFired(.vpnReturn))
        send(&m, .appLeft)
        eq(send(&m, .appActive).last, .enableHelper(attempt: 1), "late return still goes on")
        // Step 3 not connected after 60 s.
        m = ReadinessMachine(facts: facts(vpnConnected: false))
        send(&m, .setupOpened)
        send(&m, .runCheck(connectVPN: true))
        send(&m, .timerFired(.vpnConnect))
        eq(m.state(of: .check), .needsAttention(.connect(.vpnNotConnected)))
        // Step 3 with no pairing does nothing.
        m = ReadinessMachine(facts: facts(paired: false))
        eq(send(&m, .runCheck(connectVPN: false)), [])
        // The test step fails and shows it; Try Again counts.
        m = ReadinessMachine(facts: facts(checked: true))
        send(&m, .setupOpened)
        send(&m, .helperStarted); send(&m, .attachTimeout)
        eq(m.state(of: .test), .needsAttention(.connect(.helperTimeout)))
        quiet(send(&m, .facts(facts(checked: true))), "a failed test is not restarted by a facts poll")
        eq(send(&m, .retryConnect), [.enableHelper(attempt: 1)])
        eq(m.tries, 1)
        // The check starts by itself (VPN connected) and fails.
        m = ReadinessMachine(facts: facts())
        send(&m, .setupOpened)
        send(&m, .prepareDone(.failed(resetText)))
        eq(m.state(of: .check), .needsAttention(.connect(.pairingRefused(resetText))), "a refused pairing stops the check")
    }

    static func resetAndPairAgain() {
        var m = ReadinessMachine(facts: facts(checked: true))
        send(&m, .setupOpened)
        send(&m, .helperStarted); send(&m, .attachTimeout)
        send(&m, .retryConnect); send(&m, .helperStarted); send(&m, .attachTimeout)
        send(&m, .retryConnect); send(&m, .helperStarted); send(&m, .attachTimeout)
        expect(m.showsResetSupport, "reset shown after two tries")
        eq(send(&m, .resetSupport), [.persistChecked(false), .resetSupportFiles])
        expect(!m.facts.checked, "check forgotten")
        eq(m.state(of: .check), .working)
        eq(send(&m, .resetDone(success: true)), [.prepare], "step 3 runs again")
        expect(!m.showsResetSupport, "count cleared")
        // Pair Again: the file on disk is not trusted until a new pairing finishes; the check is cleared.
        m = ReadinessMachine(facts: facts(checked: true))
        eq(send(&m, .pairAgain), [.persistChecked(false), .persistDistrusted(true)])
        eq(m.state(of: .allowPairing), .waiting)
        eq(m.state(of: .check), .waiting)
        eq(send(&m, .startPairing), [.startPairing])
        send(&m, .pairingFinished)
        eq(m.state(of: .allowPairing), .done)
        // Pairing fails, then works.
        m = ReadinessMachine(facts: facts(paired: false))
        send(&m, .startPairing)
        send(&m, .pairingFailed(.timedOut))
        eq(m.state(of: .allowPairing), .needsAttention(.pairing(.timedOut)))
        eq(send(&m, .startPairing), [.startPairing], "Start Pairing again")
        eq(send(&m, .cancelPairing), [.cancelPairing])
        eq(m.state(of: .allowPairing), .waiting)
        // The walkthrough drives OnDevicePairing itself: the model follows with no effect.
        eq(send(&m, .pairingStarted), [])
        eq(m.state(of: .allowPairing), .working)
        eq(send(&m, .pairingStopped), [])
        eq(m.state(of: .allowPairing), .waiting)
        send(&m, .pairingFailed(.failed))
        eq(m.state(of: .allowPairing), .waiting, "a failure with no pairing running is ignored")
        // A new pairing clears a saved check at Start too.
        m = ReadinessMachine(facts: facts(checked: true))
        send(&m, .pairingFinished)
        expect(!m.facts.checked, "new pairing, new check")
    }

    // MARK: Review findings

    static func reviewFindings() {
        // 1. CS_DEBUGGED only (before iOS 26): a debugger seen by any path leads to one claim.
        var (m, e) = startMachine(facts(checked: true))
        send(&m, .helperStarted)
        eq(send(&m, .facts(facts(checked: true, debuggedOnly: true))), [.stopWatch, .cancelTimer(.retry), .claimRegion],
           "debugged flag read by a refresh while the helper waits")
        eq(m.connect, .claimingRegion)
        eq(send(&m, .facts(facts(checked: true, debuggedOnly: true))), [], "no second claim")
        send(&m, .debuggerSeen)
        send(&m, .regionResult(held: true, failure: nil))
        eq(m.connect, .ready)
        (m, e) = startMachine(facts(checked: true, debuggedOnly: true))
        eq(e, [.claimRegion], "begin with a debugger already there still claims")
        eq(m.connect, .claimingRegion)
        (m, e) = startMachine(facts(vpnConnected: false))
        let seen = send(&m, .facts(facts(vpnConnected: false, debuggedOnly: true)))
        eq(seen, [.claimRegion], "debugger seen while waiting for the VPN")
        eq(send(&m, .facts(facts(vpnConnected: false, debuggedOnly: true))), [], "once")
        // A held region is not claimed again.
        (m, e) = startMachine(facts(ready: true))
        eq(e, [])

        // 3. A check and a connect do not run together; the check has its own retry timer.
        m = ReadinessMachine(facts: facts(network: .cellularOnly))
        send(&m, .runCheck(connectVPN: false))
        eq(send(&m, .prepareDone(.failed(timeoutText))), [.startTimer(.checkRetry, seconds: 4)])
        eq(send(&m, .beginConnect(ConnectOptions())), [], "no connect while the check works")
        eq(m.connect, .checking, "the connect waits for the check")
        eq(send(&m, .timerFired(.retry)), [], "the connect timer does not move the check")
        eq(send(&m, .timerFired(.checkRetry)), [.prepare])
        (m, e) = startMachine(facts(checked: true))
        eq(send(&m, .runCheck(connectVPN: false)), [], "no check while a connect works")

        // 4. A retry after a cancel waits for the first helper request.
        (m, e) = startMachine(facts(checked: true))
        send(&m, .helperStarted)
        send(&m, .cancelConnect)
        eq(send(&m, .retryConnect), [.watchAttach(seconds: 90)], "no second helper")
        eq(m.connect, .waitingHelper)
        send(&m, .attachTimeout)
        eq(send(&m, .retryConnect), [.enableHelper(attempt: 1)], "after the wait the request is over")
        // The first request answers: then a retry may start a new one.
        (m, e) = startMachine(facts(checked: true))
        send(&m, .helperStarted)
        send(&m, .cancelConnect)
        send(&m, .helperReply(success: false, message: timeoutText))
        eq(send(&m, .retryConnect), [.enableHelper(attempt: 1)], "first request answered")
        // The first request attaches while the retry waits: claimed.
        (m, e) = startMachine(facts(checked: true))
        send(&m, .cancelConnect)
        send(&m, .retryConnect)
        eq(send(&m, .debuggerSeen), [.stopWatch, .cancelTimer(.retry), .claimRegion])

        // 5. A late check result for a file nobody checked is dropped.
        m = ReadinessMachine(facts: facts(checked: false))
        send(&m, .runCheck(connectVPN: false))
        send(&m, .pairingFinished)
        eq(send(&m, .prepareDone(.passed)), [], "late pass after a new pairing")
        expect(!m.facts.checked, "not checked")

        // 7. Leaving the VPN wait stops its poll and timer.
        for event in [ReadinessEvent.pairAgain, .pairingFinished] {
            m = ReadinessMachine(facts: facts(vpnConnected: false))
            send(&m, .runCheck(connectVPN: true))
            let out = send(&m, event)
            expect(out.contains(.pollVPN(false)) && out.contains(.cancelTimer(.vpnConnect)), "poll and timer stop on \(event): \(out)")
        }
        m = ReadinessMachine(facts: facts(vpnConnected: false, network: .cellularOnly))
        send(&m, .runCheck(connectVPN: false))
        send(&m, .prepareDone(.failed(timeoutText)))
        let r = send(&m, .pairAgain)
        expect(r.contains(.cancelTimer(.checkRetry)), "check retry timer stops: \(r)")

        // 12. A launch claim never starts while a connect works; a region failure counts only while claiming.
        (m, e) = startMachine(facts(vpnConnected: false))
        eq(send(&m, .launchClaim), [], "launch claim during a connect")
        (m, e) = startMachine(facts(checked: true))
        send(&m, .helperStarted)
        eq(send(&m, .launchClaim), [], "launch claim while the helper waits")
        eq(send(&m, .regionResult(held: false, failure: "x")), [], "failure with no claim running")
        eq(m.connect, .waitingHelper)
        (m, _) = startMachine(facts(checked: true))
        send(&m, .cancelConnect)
        send(&m, .regionResult(held: false, failure: "x"))
        eq(m.connect, .cancelled, "failure after cancel")
        var idle = ReadinessMachine(facts: facts())
        send(&idle, .regionResult(held: false, failure: "x"))
        eq(idle.connect, .idle, "failure at idle")
    }

    static func pairingKinds() {
        eq(PairingFailure.classify("Tuxedo needs Local Network access to pair. Allow it in Settings"), .localNetworkRefused)
        eq(PairingFailure.classify("Tuxedo could not announce itself on the local network."), .cannotAnnounce)
        eq(PairingFailure.classify("Pairing timed out. Try again"), .timedOut)
        eq(PairingFailure.classify("Pairing finished, but Tuxedo could not save the pairing file."), .fileNotSaved)
        eq(PairingFailure.classify("Pairing failed: x"), .failed)
        eq(PairingFailure.classify("iOS stopped Tuxedo in the background before pairing finished. Try again."), .backgroundEnded)
        eq(PairingFailure.classify("iOS stopped the pairing in the background. Try again."), .backgroundEnded)
    }
}

// Stall timers, one check at a time, a helper that is joined, a connect that waits for the check, a reopened page.
extension ReadinessTests {
    static func isEnable(_ e: ReadinessEffect) -> Bool { if case .enableHelper = e { return true } else { return false } }
    static func count(_ list: [ReadinessEffect], _ what: ReadinessEffect) -> Int { list.filter { $0 == what }.count }
    static let bothCancelled: [ReadinessEffect] = [.cancelTimer(.prepareStall), .cancelTimer(.prepareNotice)]

    // The limits are pinned with literal numbers: a change to 3 s or 18 s must fail here.
    static func stallLimits() {
        var m = ReadinessMachine(facts: facts(checked: true))
        var e = sendRaw(&m, .beginConnect(ConnectOptions()))
        expect(e.contains(.startTimer(.helperStart, seconds: 30)), "helper start limit is 30 s: \(e)")
        m = ReadinessMachine(facts: facts())
        e = sendRaw(&m, .runCheck(connectVPN: false))
        expect(e.contains(.startTimer(.prepareStall, seconds: 600)), "check limit is 600 s: \(e)")
        expect(e.contains(.startTimer(.prepareNotice, seconds: 90)), "check notice is at 90 s: \(e)")
        eq(ReadinessMachine.prepareSeconds, 600)
        eq(ReadinessMachine.prepareNoticeSeconds, 90)
        eq(ReadinessMachine.helperStartSeconds, 30)
    }

    // One check request is out at a time, and its answer, however late, is the answer.
    static func prepareRequests() {
        // The notice at 90 s is a plain line, not a failure.
        var m = ReadinessMachine(facts: facts())
        sendRaw(&m, .runCheck(connectVPN: false))
        expect(!m.prepareSlow, "not slow at first")
        sendRaw(&m, .timerFired(.prepareNotice))
        expect(m.prepareSlow, "slow after 90 s")
        eq(m.check, .preparing, "the notice changes no state")
        eq(m.state(of: .check), .working)
        var e = sendRaw(&m, .timerFired(.prepareStall))
        expect(!m.prepareSlow, "the failure replaces the notice")
        expect(e.contains(.cancelTimer(.prepareNotice)), "the notice timer stops: \(e)")

        // Try Again after the timeout joins the request that is out: no second `.prepare`.
        var sent = 1   // the first
        e = sendRaw(&m, .runCheck(connectVPN: false))
        sent += count(e, .prepare)
        eq(m.check, .preparing, "Try Again waits again")
        expect(e.contains(.startTimer(.prepareStall, seconds: 600)), "and the limit starts again: \(e)")
        sendRaw(&m, .timerFired(.prepareStall))
        e = sendRaw(&m, .runCheck(connectVPN: false))
        sent += count(e, .prepare)
        eq(sent, 1, "three taps, one request")

        // A late pass is never dropped.
        e = sendRaw(&m, .prepareDone(.passed))
        eq(m.facts.checked, true, "the late pass saves the check")
        expect(e.contains(.persistChecked(true)), "and persists it: \(e)")
        eq(m.check, .idle)
        // Out no more: the next check is a new request.
        sendRaw(&m, .resetSupport)
        sendRaw(&m, .resetDone(success: true))
        e = sendRaw(&m, .runCheck(connectVPN: false))
        eq(count(e, .prepare), 1, "after the answer a new check is a new request")

        // The pass arrives after the timeout, before any tap: the state goes on by itself.
        m = ReadinessMachine(facts: facts())
        sendRaw(&m, .setupOpened)
        eq(m.check, .preparing)
        sendRaw(&m, .timerFired(.prepareStall))
        eq(m.check, .failed(.prepareTimeout))
        e = sendRaw(&m, .prepareDone(.passed))
        eq(m.check, .idle)
        expect(e.contains { isEnable($0) }, "the test of Linux support starts: \(e)")
        eq(m.connect, .startingHelper)

        // Same, with the page closed: the check is saved and nothing starts.
        m = ReadinessMachine(facts: facts())
        sendRaw(&m, .setupOpened)
        sendRaw(&m, .timerFired(.prepareStall))
        sendRaw(&m, .setupClosed)
        e = sendRaw(&m, .prepareDone(.passed))
        eq(m.facts.checked, true)
        eq(m.check, .idle, "idle and ready")
        expect(!e.contains { isEnable($0) }, "no helper while the page is closed: \(e)")

        // A late failure is the answer of the request, never of a newer one: there is no newer one.
        m = ReadinessMachine(facts: facts())
        sendRaw(&m, .runCheck(connectVPN: false))
        sendRaw(&m, .timerFired(.prepareStall))
        e = sendRaw(&m, .prepareDone(.failed(timeoutText)))
        eq(m.check, .failed(.unreachable(timeoutText)), "the late failure shows its own cause")
        eq(count(e, .prepare), 0)
        e = sendRaw(&m, .runCheck(connectVPN: false))
        eq(count(e, .prepare), 1, "after the failure, Try Again sends a new request")
        sendRaw(&m, .prepareDone(.passed))
        eq(m.facts.checked, true, "and its answer counts")

        // A late failure while the second wait runs is that wait's answer.
        m = ReadinessMachine(facts: facts())
        sendRaw(&m, .runCheck(connectVPN: false))
        sendRaw(&m, .timerFired(.prepareStall))
        sendRaw(&m, .runCheck(connectVPN: false))
        eq(m.check, .preparing)
        sendRaw(&m, .prepareDone(.failed("connection reset by peer")))
        eq(m.check, .failed(.pairingRefused("connection reset by peer")))

        // Pair Again with a request out: the old answer is for the old file and is dropped; a new request follows.
        m = ReadinessMachine(facts: facts(checked: false))
        sendRaw(&m, .runCheck(connectVPN: false))
        sendRaw(&m, .pairAgain)
        sendRaw(&m, .pairingFinished)
        sendRaw(&m, .setupOpened)
        eq(m.check, .preparing, "the new pairing's check waits")
        e = sendRaw(&m, .prepareDone(.passed))
        eq(m.facts.checked, false, "the old answer does not count for the new file")
        eq(count(e, .prepare), 1, "a new request goes out")
        sendRaw(&m, .prepareDone(.passed))
        eq(m.facts.checked, true)

        // Connect side: the check first, then a timeout, then a late pass moves on to the helper.
        m = ReadinessMachine(facts: facts(checked: false))
        sendRaw(&m, .beginConnect(ConnectOptions()))
        sendRaw(&m, .helperStarted)
        sendRaw(&m, .helperReply(success: false, message: "something odd"))
        sendRaw(&m, .retryConnect)
        eq(m.connect, .preparing)
        sendRaw(&m, .timerFired(.prepareStall))
        eq(m.connect, .failed(.prepareTimeout))
        e = sendRaw(&m, .retryConnect)
        eq(m.connect, .preparing, "Try Again joins the check")
        eq(count(e, .prepare), 0, "no second check")
        eq(m.tries, 1, "a tap that sent nothing is not a try")
        e = sendRaw(&m, .prepareDone(.passed))
        eq(m.connect, .startingHelper, "a pass goes on to the helper")
        expect(e.contains { isEnable($0) }, "and sends it: \(e)")

        // A late pass after the person cancelled: saved, nothing starts.
        m = ReadinessMachine(facts: facts(checked: false))
        sendRaw(&m, .beginConnect(ConnectOptions()))
        sendRaw(&m, .helperStarted)
        sendRaw(&m, .helperReply(success: false, message: "something odd"))
        sendRaw(&m, .retryConnect)
        sendRaw(&m, .cancelConnect)
        e = sendRaw(&m, .prepareDone(.passed))
        eq(m.connect, .cancelled)
        eq(m.facts.checked, true)
        expect(!e.contains { isEnable($0) }, "no helper after a cancel: \(e)")

        // A late failure of the connect's check after the timeout shows its cause.
        m = ReadinessMachine(facts: facts(checked: false))
        sendRaw(&m, .beginConnect(ConnectOptions()))
        sendRaw(&m, .helperStarted)
        sendRaw(&m, .helperReply(success: false, message: "something odd"))
        sendRaw(&m, .retryConnect)
        sendRaw(&m, .timerFired(.prepareStall))
        sendRaw(&m, .prepareDone(.failed("connection reset by peer")))
        eq(m.connect, .failed(.pairingRefused("connection reset by peer")))
    }

    // After `.helperNotStarted`, Try Again does something at once.
    static func helperJoin() {
        var m = ReadinessMachine(facts: facts(checked: true))
        sendRaw(&m, .beginConnect(ConnectOptions()))
        sendRaw(&m, .timerFired(.helperStart))
        eq(m.connect, .failed(.helperNotStarted))
        var e = sendRaw(&m, .retryConnect)
        eq(m.connect, .startingHelper, "Try Again shows the working state")
        expect(!e.contains { isEnable($0) }, "no second helper: \(e)")
        expect(e.contains(.startTimer(.helperStart, seconds: 30)), "the start limit runs again: \(e)")
        eq(m.tries, 0, "a tap that sent nothing is not a try")
        e = sendRaw(&m, .helperStarted)
        eq(m.connect, .waitingHelper, "the late start is taken")
        expect(e.contains(.watchAttach(seconds: 90)), "and the attach wait begins: \(e)")
        expect(e.contains(.cancelTimer(.helperStart)), "the start timer stops: \(e)")

        // The late start arrives before any tap.
        m = ReadinessMachine(facts: facts(checked: true))
        sendRaw(&m, .beginConnect(ConnectOptions()))
        sendRaw(&m, .timerFired(.helperStart))
        e = sendRaw(&m, .helperStarted)
        eq(m.connect, .waitingHelper, "a late start moves the failure on")
        expect(e.contains(.watchAttach(seconds: 90)), "\(e)")

        // The first request ended (it failed): Try Again sends a new one, and it is a try.
        m = ReadinessMachine(facts: facts(checked: true))
        sendRaw(&m, .beginConnect(ConnectOptions()))
        sendRaw(&m, .timerFired(.helperStart))
        sendRaw(&m, .helperFailed("Tuxedo's helper stopped unexpectedly."))
        e = sendRaw(&m, .retryConnect)
        expect(e.contains { isEnable($0) }, "a new request: \(e)")
        eq(m.tries, 1)

        // The helper started, then never attached: Try Again joins the wait (no new helper) and is not a try.
        m = ReadinessMachine(facts: facts(checked: true))
        sendRaw(&m, .beginConnect(ConnectOptions()))
        sendRaw(&m, .helperStarted)
        sendRaw(&m, .cancelConnect)
        e = sendRaw(&m, .retryConnect)
        eq(m.connect, .waitingHelper)
        expect(!e.contains { isEnable($0) }, "\(e)")
        eq(m.tries, 0)
    }

    // Every exit from a waiting state stops both timers.
    static func timerExits() {
        func checkWaiting() -> ReadinessMachine {
            var m = ReadinessMachine(facts: facts())
            sendRaw(&m, .runCheck(connectVPN: false))
            return m
        }
        func connectWaiting() -> ReadinessMachine {
            var m = ReadinessMachine(facts: facts(checked: false))
            sendRaw(&m, .beginConnect(ConnectOptions()))
            sendRaw(&m, .helperStarted)
            sendRaw(&m, .helperReply(success: false, message: "something odd"))
            sendRaw(&m, .retryConnect)
            eq(m.connect, .preparing)
            return m
        }
        func stops(_ e: [ReadinessEffect], _ what: String, line: Int = #line) {
            for c in bothCancelled { expect(e.contains(c), "\(what): \(c) missing in \(e)", line: line) }
        }

        var m = connectWaiting()
        stops(sendRaw(&m, .cancelConnect), "cancel while preparing")
        m = connectWaiting()
        stops(sendRaw(&m, .regionResult(held: true, failure: nil)), "region held makes the connect ready")
        eq(m.connect, .ready)
        m = connectWaiting()
        stops(sendRaw(&m, .prepareDone(.failed("something odd"))), "failure")
        m = connectWaiting()
        stops(sendRaw(&m, .prepareDone(.passed)), "pass")
        m = ReadinessMachine(facts: facts(checked: false, network: .cellularOnly))
        sendRaw(&m, .beginConnect(ConnectOptions()))
        sendRaw(&m, .helperStarted)
        sendRaw(&m, .helperReply(success: false, message: "something odd"))
        sendRaw(&m, .retryConnect)
        stops(sendRaw(&m, .prepareDone(.failed(timeoutText))), "retry")
        eq(m.connect, .retrying(next: 2))
        m = connectWaiting()
        stops(sendRaw(&m, .timerFired(.prepareStall)), "timeout")

        m = checkWaiting()
        stops(sendRaw(&m, .pairAgain), "Pair Again")
        m = checkWaiting()
        stops(sendRaw(&m, .resetSupport), "reset")
        m = checkWaiting()
        stops(sendRaw(&m, .prepareDone(.passed)), "pass")
        m = checkWaiting()
        stops(sendRaw(&m, .prepareDone(.failed("something odd"))), "failure")
        m = checkWaiting()
        stops(sendRaw(&m, .pairingFinished), "a new pairing")
        m = ReadinessMachine(facts: facts(network: .cellularOnly))
        sendRaw(&m, .runCheck(connectVPN: false))
        stops(sendRaw(&m, .prepareDone(.failed(timeoutText))), "check retry")

        // A timer that fires after its state ended changes nothing.
        m = checkWaiting()
        sendRaw(&m, .prepareDone(.passed))
        let before = m
        sendRaw(&m, .timerFired(.prepareStall))
        sendRaw(&m, .timerFired(.prepareNotice))
        eq(m, before, "late fire after the pass")
        m = connectWaiting()
        sendRaw(&m, .cancelConnect)
        let cancelled = m
        sendRaw(&m, .timerFired(.prepareStall))
        eq(m, cancelled, "late fire after a cancel")
        m = ReadinessMachine(facts: facts(checked: true))
        sendRaw(&m, .beginConnect(ConnectOptions()))
        sendRaw(&m, .cancelConnect)
        let c2 = m
        sendRaw(&m, .timerFired(.helperStart))
        eq(m, c2, "late helper-start fire after a cancel")

        // The helper start timer stops on every exit of `.startingHelper`.
        func starting() -> ReadinessMachine {
            var m = ReadinessMachine(facts: facts(checked: true))
            sendRaw(&m, .beginConnect(ConnectOptions()))
            return m
        }
        let stopHelper = ReadinessEffect.cancelTimer(.helperStart)
        m = starting(); expect(sendRaw(&m, .helperStarted).contains(stopHelper), "started")
        m = starting(); expect(sendRaw(&m, .cancelConnect).contains(stopHelper), "cancel")
        m = starting(); expect(sendRaw(&m, .helperFailed("x")).contains(stopHelper), "helper failed")
        m = starting(); expect(sendRaw(&m, .debuggerSeen).contains(stopHelper), "debugger seen")
        m = starting(); expect(sendRaw(&m, .attachRefused(.scriptMissing)).contains(stopHelper), "refused")
        m = starting(); expect(sendRaw(&m, .regionResult(held: true, failure: nil)).contains(stopHelper), "region held")
        m = starting(); expect(sendRaw(&m, .pairAgain).contains(stopHelper), "pair again")
        m = ReadinessMachine(facts: facts(checked: true, network: .cellularOnly))
        sendRaw(&m, .beginConnect(ConnectOptions()))
        expect(sendRaw(&m, .helperReply(success: false, message: timeoutText)).contains(stopHelper), "retry by itself")
    }

    // A connect asked while the check works waits for it.
    static func deferredConnect() {
        var m = ReadinessMachine(facts: facts())
        sendRaw(&m, .runCheck(connectVPN: false))
        var e = sendRaw(&m, .beginConnect(ConnectOptions()))
        eq(m.connect, .checking, "Start shows work, not a failure")
        expect(m.busy, "the cover sees work")
        expect(!e.contains { isEnable($0) }, "no helper beside the check: \(e)")
        e = sendRaw(&m, .prepareDone(.passed))
        eq(m.connect, .startingHelper, "the connect goes on when the check passes")
        expect(e.contains { isEnable($0) }, "\(e)")

        m = ReadinessMachine(facts: facts())
        sendRaw(&m, .runCheck(connectVPN: false))
        sendRaw(&m, .beginConnect(ConnectOptions()))
        sendRaw(&m, .prepareDone(.failed("connection reset by peer")))
        eq(m.connect, .failed(.pairingRefused("connection reset by peer")), "the connect fails with the check's failure")

        m = ReadinessMachine(facts: facts())
        sendRaw(&m, .runCheck(connectVPN: false))
        sendRaw(&m, .beginConnect(ConnectOptions()))
        sendRaw(&m, .timerFired(.prepareStall))
        eq(m.connect, .failed(.prepareTimeout), "a stalled check ends the waiting connect")

        m = ReadinessMachine(facts: facts())
        sendRaw(&m, .runCheck(connectVPN: false))
        sendRaw(&m, .beginConnect(ConnectOptions()))
        sendRaw(&m, .cancelConnect)
        eq(m.connect, .cancelled)
        e = sendRaw(&m, .prepareDone(.passed))
        eq(m.connect, .cancelled, "a cancel is kept")
        expect(!e.contains { isEnable($0) }, "\(e)")

        // The check waits for LocalDevVPN: the connect waits too; Pair Again ends both.
        m = ReadinessMachine(facts: facts(vpnConnected: false))
        sendRaw(&m, .runCheck(connectVPN: true))
        sendRaw(&m, .beginConnect(ConnectOptions()))
        eq(m.connect, .checking)
        e = sendRaw(&m, .pairAgain)
        eq(m.connect, .idle)
        expect(!e.contains { isEnable($0) }, "\(e)")
    }

    // A reopened page shows no failure of the last visit and no count of old tries; work in progress stays.
    static func reopen() {
        var m = ReadinessMachine(facts: facts(paired: false))
        sendRaw(&m, .startPairing)
        sendRaw(&m, .pairingFailed(.timedOut))
        sendRaw(&m, .setupClosed)
        sendRaw(&m, .setupOpened)
        eq(m.pairing, .idle, "a finished pairing failure goes")
        eq(m.state(of: .allowPairing), .waiting)

        m = ReadinessMachine(facts: facts(paired: false))
        sendRaw(&m, .startPairing)
        sendRaw(&m, .setupClosed)
        sendRaw(&m, .setupOpened)
        eq(m.pairing, .working, "pairing in progress stays")

        m = ReadinessMachine(facts: facts(vpnConnected: true, network: .wifi))
        sendRaw(&m, .runCheck(connectVPN: false))
        sendRaw(&m, .prepareDone(.failed(timeoutText)))
        eq(m.state(of: .check), .needsAttention(.connect(.unreachable(timeoutText))))
        sendRaw(&m, .setupClosed)
        sendRaw(&m, .setupOpened)
        eq(m.check, .preparing, "the failure of the last visit is gone; opening starts the check again")

        m = ReadinessMachine(facts: facts())
        sendRaw(&m, .runCheck(connectVPN: false))
        sendRaw(&m, .setupClosed)
        sendRaw(&m, .setupOpened)
        eq(m.check, .preparing, "a check in progress stays")

        m = ReadinessMachine(facts: facts(checked: true))
        sendRaw(&m, .beginConnect(ConnectOptions()))
        sendRaw(&m, .helperStarted)
        sendRaw(&m, .attachTimeout)
        sendRaw(&m, .retryConnect)
        sendRaw(&m, .helperStarted)
        sendRaw(&m, .attachTimeout)
        sendRaw(&m, .retryConnect)
        sendRaw(&m, .helperStarted)
        sendRaw(&m, .attachTimeout)
        expect(m.tries >= 2, "tries counted: \(m.tries)")
        sendRaw(&m, .setupClosed)
        sendRaw(&m, .setupOpened)
        eq(m.tries, 0, "tries are cleared on open")
        expect(!m.showsResetSupport, "no Reset Support Files from an old visit")
        eq(m.connect, .startingHelper, "the stale failure is gone; the test starts again")

        m = ReadinessMachine(facts: facts(checked: true))
        sendRaw(&m, .beginConnect(ConnectOptions()))
        sendRaw(&m, .helperStarted)
        sendRaw(&m, .setupOpened)
        eq(m.connect, .waitingHelper, "a connect in progress stays")
    }

    // Pair Again is saved, so a kill does not trust the old file again.
    static func distrust() {
        var m = ReadinessMachine(facts: facts(checked: true))
        var e = sendRaw(&m, .pairAgain)
        expect(e.contains(.persistDistrusted(true)), "saved: \(e)")
        eq(m.facts.distrusted, true)
        // A refresh that read the disk before does not clear it.
        var f = m.facts; f.distrusted = false
        sendRaw(&m, .facts(f))
        eq(m.pairingDistrusted, true, "only a new pairing clears it")
        // A new process with the saved flag starts at step 1.
        var disk = ReadinessFacts()
        disk.hasPairing = true; disk.distrusted = true; disk.checked = false
        let relaunched = ReadinessMachine(facts: disk)
        eq(relaunched.state(of: .allowPairing), .waiting)
        e = sendRaw(&m, .pairingFinished)
        expect(e.contains(.persistDistrusted(false)), "cleared when a new pairing is saved: \(e)")
        eq(m.pairingDistrusted, false)
        eq(m.state(of: .allowPairing), .done)
        // Start finds no pairing while the old file is distrusted.
        var distrusted = ReadinessMachine(facts: disk)
        sendRaw(&distrusted, .beginConnect(ConnectOptions()))
        eq(distrusted.connect, .failed(.noPairing))
    }
}
