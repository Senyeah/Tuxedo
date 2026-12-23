// SPDX-License-Identifier: GPL-2.0-or-later
import Foundation

@main
struct SetUpLinuxTests {
    nonisolated(unsafe) static var failures = 0
    nonisolated(unsafe) static var checks = 0

    static func expect(_ ok: Bool, _ message: @autoclosure () -> String, line: Int = #line) {
        checks += 1
        if !ok { failures += 1; print("FAIL line \(line): \(message())") }
    }
    static func eq<T: Equatable>(_ a: T, _ b: T, _ message: String = "", line: Int = #line) {
        expect(a == b, "\(message) got \(a), want \(b)", line: line)
    }

    static func facts(paired: Bool = true, checked: Bool = false, vpnInstalled: Bool = true, vpnConnected: Bool = true,
                      ready: Bool = false, method: ConnectMethod = .builtIn, network: NetworkSituation = .wifi,
                      own: Bool = false, debuggedOnly: Bool = false) -> ReadinessFacts {
        var f = ReadinessFacts()
        f.hasPairing = paired; f.checked = checked; f.vpnInstalled = vpnInstalled; f.vpnConnected = vpnConnected
        f.launchReady = ready || debuggedOnly; f.regionHeld = ready; f.method = method; f.network = network
        f.canGrantOwnJIT = own
        return f
    }
    static func machine(_ f: ReadinessFacts, open: Bool = true) -> ReadinessMachine {
        var m = ReadinessMachine(facts: f)
        if open { _ = m.handle(.setupOpened) }
        return m
    }
    static let env = SetUpLinuxEnvironment()
    static func page(_ m: ReadinessMachine, _ e: SetUpLinuxEnvironment = env, code: String? = nil, limited: Bool = false) -> SetUpLinuxPage {
        SetUpLinuxModel.page(machine: m, env: e, pairing: SetUpLinuxPairingView(code: code, backgroundLimited: limited))
    }
    /// The check and the test are one row.
    static func row(_ p: SetUpLinuxPage, _ s: SetupStep) -> SetUpLinuxRow {
        let last: Set<SetupStep> = [.check, .test]
        return p.rows.first { $0.step == s || (last.contains(s) && last.contains($0.step)) }!
    }

    static let timeoutText = "Timed out connecting to 10.7.0.1:49152"

    static func main() {
        modes()
        alreadyWorks()
        slowCheck()
        stepOrder()
        step1()
        step3()
        step4()
        failureTexts()
        oneProminentButton()
        killAndReturn()
        otherWays()
        startTexts()
        wording()
        firstRun()
        print("set-up-linux: \(checks - failures) of \(checks) checks passed")
        if failures > 0 { exit(1) }
    }

    // The first page of a new install: the next part is clear after each one.
    static func firstRun() {
        eq(FirstRunModel.parts(allowed: false).map(\.state), [.now, .later, .later])
        eq(FirstRunModel.parts(allowed: true).map(\.state), [.done, .now, .later])
        eq(FirstRunModel.parts(allowed: false).map(\.title), ["Allow Linux", "Create a machine", "Start it"])
        eq(FirstRunModel.allowed(.done), true)
        eq(FirstRunModel.allowed(.otherMethod(.stikDebug)), true)
        eq(FirstRunModel.allowed(.steps), false)
        eq(FirstRunModel.allowed(.notSupported(.chipTooOld)), false)
    }

    // MARK: Which mode

    static func modes() {
        var e = env
        e.chipTooOld = true
        eq(page(machine(facts()), e).mode, .notSupported(.chipTooOld))
        eq(page(machine(facts()), e).primary?.action, .close)
        e = env; e.helper = .missing
        eq(page(machine(facts()), e).mode, .notSupported(.helperMissing))
        eq(page(machine(facts()), e).primary?.action, .close)
        e.helper = .liveContainer
        eq(page(machine(facts()), e).primary?.action, .otherWays)
        e.helper = .oldSystem
        eq(page(machine(facts()), e).mode, .notSupported(.oldSystem))
        e.helper = .simulator
        eq(page(machine(facts()), e).mode, .notSupported(.simulator))

        // iOS 26: no pairing and no way to make one is Not Supported; a pairing file made elsewhere is not.
        e = env; e.pairsOnDevice = false
        eq(page(machine(facts(paired: false)), e).mode, .notSupported(.pairsOnlyFromIOS27))
        eq(page(machine(facts(paired: false)), e).primary?.action, .otherWays)
        eq(page(machine(facts(paired: true)), e).mode, .steps, "an imported pairing file passes on iOS 26")

        // A chip too old wins over every other state.
        e = env; e.chipTooOld = true; e.helper = .oldSystem
        eq(page(machine(facts(checked: true, ready: true)), e).mode, .notSupported(.chipTooOld))

        // Another method has no gate: no pairing is needed, and the helper's limits do not matter.
        e = env; e.helper = .oldSystem
        for method in [ConnectMethod.stikDebug, .trollStore, .jailbreak] {
            let p = page(machine(facts(paired: false, method: method)), e)
            eq(p.mode, .otherMethod(method))
            eq(p.rows.count, 0, "no steps for \(method)")
            eq(p.primary?.action, .finish)
        }
        eq(page(machine(facts(checked: true, ready: true)), env).mode, .done)
        eq(page(machine(facts(checked: true, ready: true)), env).headline, ["Linux works on this iPhone."])
        e = env; e.device = "iPad"
        eq(page(machine(facts(checked: true, ready: true)), e).headline, ["Linux works on this iPad."])
    }

    // MARK: Linux already works

    // A device where Linux already works is never told "Not Supported" or "Start Pairing".
    static func alreadyWorks() {
        // 1. A debugger at launch (CS_DEBUGGED only), no pairing: the page says it works.
        eq(page(machine(facts(paired: false, debuggedOnly: true))).mode, .done, "debugger at launch")
        // 2. LiveContainer with JIT on.
        var e = env; e.helper = .liveContainer
        eq(page(machine(facts(paired: false, ready: true)), e).mode, .done, "LiveContainer with JIT on")
        eq(page(machine(facts(paired: false, ready: true)), e).headline, ["Linux works on this iPhone."])
        // 3. Before iOS 26 on a device that grants its own JIT.
        e = env; e.helper = .oldSystem
        eq(page(machine(facts(paired: false, own: true)), e).mode, .done, "old iOS with the own-grant path")
        // 4. iOS 26 (no on-device pairing) with the region held by another way.
        e = env; e.pairsOnDevice = false
        eq(page(machine(facts(paired: false, ready: true)), e).mode, .done, "iOS 26 with a held region")
        // 5. A copy with no helper that has JIT anyway.
        e = env; e.helper = .missing
        eq(page(machine(facts(paired: false, debuggedOnly: true)), e).mode, .done, "no helper, debugger present")
        // A held region with no flag from the process, and the silent check, count too.
        var held = facts(paired: false); held.regionHeld = true
        eq(page(machine(held)).mode, .done, "held region")
        eq(machine(facts(paired: false, ready: true)).facts.silentCheck, .ready)
        // The simulator makes its own JIT: it works.
        e = env; e.helper = .simulator
        eq(page(machine(facts(paired: false, own: true)), e).mode, .done, "simulator with its own region")
        // Controls: none of the flags, the old answers stay.
        e = env; e.helper = .liveContainer
        eq(page(machine(facts(paired: false)), e).mode, .notSupported(.liveContainer), "LiveContainer without JIT")
        e = env; e.helper = .oldSystem
        eq(page(machine(facts(paired: false)), e).mode, .notSupported(.oldSystem))
        e = env; e.pairsOnDevice = false
        eq(page(machine(facts(paired: false)), e).mode, .notSupported(.pairsOnlyFromIOS27))
        // A chip too old still wins.
        e = env; e.chipTooOld = true
        eq(page(machine(facts(ready: true)), e).mode, .notSupported(.chipTooOld))
    }

    // The check says at 90 s that it is slow; it is no failure.
    static func slowCheck() {
        var m = machine(facts(vpnConnected: true))
        _ = m.handle(.runCheck(connectVPN: false))
        eq(row(page(m), .check).detail, ["Tuxedo is preparing this iPhone."])
        _ = m.handle(.timerFired(.prepareNotice))
        eq(row(page(m), .check).detail, ["Tuxedo is preparing this iPhone.", "This can take a few minutes on a slow network."])
        eq(row(page(m), .check).state, .working, "still working, no failure")
        eq(page(m).primary, nil)
        // The same line when the helper's own check runs inside Start.
        var c = machine(facts(checked: false), open: false)
        _ = c.handle(.beginConnect(ConnectOptions(origin: .setup, connectVPN: false, method: .builtIn)))
        _ = c.handle(.helperStarted)
        _ = c.handle(.helperReply(success: false, message: "something odd"))
        _ = c.handle(.retryConnect)
        eq(c.connect, .preparing)
        _ = c.handle(.timerFired(.prepareNotice))
        eq(c.prepareSlow, true)
        // The timeout replaces the line with the failure.
        _ = m.handle(.timerFired(.prepareStall))
        eq(row(page(m), .check).detail, ["Preparing this iPhone took too long. Connect LocalDevVPN and try again."])
        // Try Again waits again, and the line returns after another 90 s.
        _ = m.handle(.runCheck(connectVPN: false))
        eq(row(page(m), .check).detail, ["Tuxedo is preparing this iPhone."])
        _ = m.handle(.timerFired(.prepareNotice))
        expect(row(page(m), .check).detail.contains("This can take a few minutes on a slow network."), "again")
    }

    // MARK: Steps

    static func stepOrder() {
        // Fresh: step 1, and only its row has detail.
        var m = machine(facts(paired: false, vpnInstalled: false, vpnConnected: false))
        var p = page(m)
        eq(p.current, .allowPairing)
        eq(p.primary, SetUpLinuxButton(action: .startPairing, title: "Start Pairing"))
        eq(p.rows.map(\.stateWord), ["Next", "Later", "Later"])
        eq(p.stepLine, "Step 1 of 3: Pair")
        eq(p.rows.map(\.hint), [nil, "Opens the App Store", "About 1 minute, by itself"])
        expect(p.rows.filter { !$0.detail.isEmpty }.map(\.step) == [.allowPairing], "only the current row shows detail")
        eq(p.rows.map(\.title), ["Pair", "Get LocalDevVPN", "Test Linux"])
        eq(p.secondary?.title, "Other Ways to Allow Linux")
        eq(p.intro.count, 1)

        // Paired, VPN not installed: step 2 asks to get it. Tuxedo cannot install it.
        _ = m.handle(.pairingFinished)
        p = page(m)
        eq(p.current, .getVPN)
        eq(p.primary?.action, .getLocalDevVPN)
        eq(row(p, .allowPairing).stateWord, "Done")
        expect(row(p, .getVPN).detail.contains("Tuxedo cannot install it for you."), "text names the limit")
        eq(row(p, .allowPairing).buttons.map(\.action), [.pairAgain], "a finished pairing can be done again")

        // Installed, not connected: step 3 offers the connect.
        var f = m.facts; f.vpnInstalled = true; f.vpnConnected = false
        _ = m.handle(.facts(f))
        p = page(m)
        eq(p.current, .check)
        eq(p.primary, SetUpLinuxButton(action: .connectLocalDevVPN, title: "Connect LocalDevVPN"))
        eq(row(p, .getVPN).stateWord, "Done")
        eq(row(p, .check).note, "If iOS asks to add a VPN setting, tap Allow.")

        // Connected: the check starts by itself, no button.
        f.vpnConnected = true
        _ = m.handle(.facts(f))
        p = page(m)
        eq(p.current, .check)
        eq(row(p, .check).state, .working)
        eq(p.primary, nil, "nothing to tap while the check works")
        eq(row(p, .check).detail, ["Tuxedo is preparing this iPhone."])

        // The check passes: step 4 works by itself.
        _ = m.handle(.prepareDone(.passed))
        p = page(m)
        eq(p.current, .test)
        eq(row(p, .test).state, .working)
        eq(row(p, .test).detail, ["Tuxedo tests Linux support for up to 90 seconds. Keep Tuxedo open."])
        eq(p.primary, nil)
        _ = m.handle(.helperStarted)
        _ = m.handle(.regionResult(held: true, failure: nil))
        p = page(m)
        eq(p.mode, .done)
        eq(p.current, nil)
        eq(p.primary?.title, "Done")
        eq(p.rows.map(\.stateWord), ["Done", "Done", "Done"])
    }

    static func step1() {
        var m = machine(facts(paired: false))
        _ = m.handle(.startPairing)
        var p = page(m)
        eq(row(p, .allowPairing).state, .working)
        eq(p.path, ["Settings", "Privacy & Security", "Developer Mode", "Pair with Tuxedo"], "the path stays on the page")
        eq(row(p, .allowPairing).detail, ["Tap Pair with Tuxedo in Settings to get the code."], "before the code arrives")
        eq(row(p, .allowPairing).code, nil)
        eq(row(p, .allowPairing).note, nil, "the time left says it")
        eq(p.primary, SetUpLinuxButton(action: .openSettings, title: "Open Settings"), "the main button opens Settings")
        eq(row(p, .allowPairing).buttons.map(\.title), ["Cancel Pairing"])
        eq(p.footnote, nil)
        p = page(m, code: "482196")
        eq(row(p, .allowPairing).code, "482196")
        eq(row(p, .allowPairing).detail, [])
        eq(p.path.count, 4)
        p = page(m, code: nil, limited: true)
        eq(p.footnote, "Open Settings at once, because Tuxedo can wait 30 seconds.", "background limit text")
        eq(SetUpLinuxModel.codeNote(secondsLeft: 252, hasCode: true, notifies: true), "4:12 left. The code is in a notification too.")
        eq(SetUpLinuxModel.codeNote(secondsLeft: 252, hasCode: true, notifies: false), "4:12 left.", "no claim without permission")
        eq(SetUpLinuxModel.codeNote(secondsLeft: 9, hasCode: false, notifies: true), "0:09 left.")
        eq(SetUpLinuxModel.codeNote(secondsLeft: nil, hasCode: false, notifies: true), nil)
        // Paired with LocalDevVPN up: the last step starts by itself.
        var next = machine(facts(paired: false))
        _ = next.handle(.startPairing)
        _ = next.handle(.pairingFinished)
        eq(page(next).current, .check)
        eq(row(page(next), .check).state, .working)
        eq(page(next).stepLine, "Step 3 of 3: Test Linux")
        eq(page(next).path, [])

        // Each failure: its text and its buttons (design 3.1b).
        let cases: [(PairingFailure, String, [String])] = [
            (.localNetworkRefused, "Turn on Local Network for Tuxedo in Settings, Apps, Tuxedo.", ["Open Settings", "Try Again"]),
            (.cannotAnnounce, "Tuxedo could not announce itself. Turn on Wi-Fi.", ["Try Again"]),
            (.timedOut, "Pairing timed out. Tap Start Pairing and finish within 5 minutes.", ["Start Pairing"]),
            (.backgroundEnded, "iOS stopped Tuxedo before pairing finished. Tap Start Pairing, then open Settings at once.", ["Start Pairing"]),
            (.failed, "Pairing failed. Tap Start Pairing.", ["Start Pairing"]),
            (.fileNotSaved, "Tuxedo could not save the pairing. Tap Start Pairing.", ["Start Pairing"]),
        ]
        for (kind, first, buttons) in cases {
            var f = machine(facts(paired: false))
            _ = f.handle(.startPairing)
            _ = f.handle(.pairingFailed(kind))
            let shown = page(f)
            eq(row(shown, .allowPairing).state, .needsAttention(.pairing(kind)))
            eq(row(shown, .allowPairing).detail.first, first, "\(kind) text")
            let all = [shown.primary].compactMap { $0 } + row(shown, .allowPairing).buttons
            eq(Set(all.map(\.title)), Set(buttons), "\(kind) buttons")
            expect(shown.primary != nil, "\(kind) has a button to press")
            expect(all.allSatisfy { $0.action == .startPairing || $0.action == .openSettings }, "\(kind) actions")
        }
        // A start after a failure, then a cancel.
        var f = machine(facts(paired: false))
        _ = f.handle(.startPairing)
        _ = f.handle(.pairingFailed(.timedOut))
        _ = f.handle(.startPairing)
        eq(row(page(f), .allowPairing).state, .working, "Start Pairing after a failure works")
        _ = f.handle(.cancelPairing)
        eq(row(page(f), .allowPairing).state, .waiting, "Cancel Pairing returns to the start")
        eq(page(f).primary?.action, .startPairing)
    }

    static func step3() {
        // Check started with the VPN to connect first, and the 60 s timer fired.
        var m = machine(facts(vpnConnected: false))
        _ = m.handle(.runCheck(connectVPN: true))
        var p = page(m)
        eq(row(p, .check).state, .working)
        eq(row(p, .check).detail.first, "Tuxedo is connecting LocalDevVPN.")
        eq(p.primary, nil)
        _ = m.handle(.timerFired(.vpnConnect))
        p = page(m)
        eq(row(p, .check).state, .needsAttention(.connect(.vpnNotConnected)))
        eq(row(p, .check).detail, ["Open LocalDevVPN and tap Connect."])
        eq(p.primary, SetUpLinuxButton(action: .openLocalDevVPN, title: "Open LocalDevVPN"))
        expect(row(p, .check).buttons.isEmpty, "the prominent button is not repeated in the row")

        // The check fails.
        m = machine(facts(vpnConnected: true))
        _ = m.handle(.runCheck(connectVPN: false))
        _ = m.handle(.prepareDone(.failed(timeoutText)))
        p = page(m)
        eq(row(p, .check).state, .needsAttention(.connect(.unreachable(timeoutText))))
        eq(row(p, .check).detail, ["Tuxedo could not reach this iPhone.", "Connect LocalDevVPN, then try again."])
        eq(p.primary?.title, "Try Again")
        eq(p.primary?.action, .retryCheck(connectVPN: false))
        eq(row(p, .check).buttons.map(\.action), [.retryCheck(connectVPN: true)], "Connect LocalDevVPN beside it")

        // Cellular: three attempts by themselves, then the long advice.
        m = machine(facts(vpnConnected: true, network: .cellularOnly))
        _ = m.handle(.runCheck(connectVPN: false))
        _ = m.handle(.prepareDone(.failed(timeoutText)))
        p = page(m)
        eq(row(p, .check).state, .working, "retrying is working")
        eq(row(p, .check).detail, ["Retrying over LocalDevVPN (2 of 3)…"])
        _ = m.handle(.timerFired(.checkRetry))
        _ = m.handle(.prepareDone(.failed(timeoutText)))
        _ = m.handle(.timerFired(.checkRetry))
        _ = m.handle(.prepareDone(.failed(timeoutText)))
        p = page(m)
        eq(row(p, .check).state, .needsAttention(.connect(.cellularOnly(timeoutText))))
        eq(row(p, .check).detail.count, 1)
        expect(row(p, .check).detail[0].hasPrefix("LocalDevVPN can show Connected while iOS uses cellular."), "cellular advice")

        // The check never answers.
        m = machine(facts(vpnConnected: true))
        _ = m.handle(.runCheck(connectVPN: false))
        _ = m.handle(.timerFired(.prepareStall))
        p = page(m)
        eq(row(p, .check).detail.first, "Preparing this iPhone took too long. Connect LocalDevVPN and try again.")
        eq(p.primary?.action, .retryCheck(connectVPN: false))

        // The pairing no longer works.
        m = machine(facts(vpnConnected: true))
        _ = m.handle(.runCheck(connectVPN: false))
        _ = m.handle(.prepareDone(.failed("connection reset by peer")))
        p = page(m)
        eq(p.primary?.action, .pairAgain, "Pair Again is the button for a closed connection")
        eq(row(p, .check).detail.first, "This iPhone no longer accepts the pairing. Pair again.")
        eq(row(p, .check).buttons.map(\.action), [.retryCheck(connectVPN: true)])
        _ = m.handle(.pairAgain)
        p = page(m)
        eq(p.current, .allowPairing, "Pair Again goes back to step 1")
        eq(row(p, .allowPairing).state, .waiting)
    }

    static func step4() {
        // The helper never attaches: Try Again, then Reset Support Files after two tries.
        var m = machine(facts(checked: true))
        eq(page(m).current, .test)
        _ = m.handle(.helperStarted)
        _ = m.handle(.attachTimeout)
        var p = page(m)
        eq(row(p, .test).state, .needsAttention(.connect(.helperTimeout)))
        eq(row(p, .test).detail, ["Linux support did not turn on. Connect LocalDevVPN and try again."])
        eq(p.primary, SetUpLinuxButton(action: .retryTest, title: "Try Again"))
        expect(!row(p, .test).buttons.contains { $0.action == .resetSupportFiles }, "no reset before two tries")
        _ = m.handle(.retryConnect)
        _ = m.handle(.helperReply(success: false, message: "x"))
        _ = m.handle(.retryConnect)
        _ = m.handle(.helperStarted)
        _ = m.handle(.attachTimeout)
        p = page(m)
        expect(row(p, .test).buttons.contains(SetUpLinuxButton(action: .resetSupportFiles, title: "Reset Support Files")), "reset after two tries")
        eq(row(p, .test).note, "Tuxedo deletes the files it prepared, then prepares them again.")

        // The request never starts.
        m = machine(facts(checked: true))
        _ = m.handle(.timerFired(.helperStart))
        p = page(m)
        eq(row(p, .test).detail.first, "Tuxedo's helper did not start. Close Tuxedo and open it again.")
        eq(p.primary?.action, .retryTest)

        // Cellular retry text for the attach.
        m = machine(facts(checked: true, network: .cellularOnly))
        _ = m.handle(.helperStarted)
        _ = m.handle(.helperReply(success: false, message: timeoutText))
        eq(row(page(m), .test).detail, ["Retrying over LocalDevVPN (2 of 3)…"])

        // Words of the helper that nothing explains follow a plain line.
        m = machine(facts(checked: true))
        _ = m.handle(.helperStarted)
        _ = m.handle(.helperFailed("Tuxedo's JIT helper stopped unexpectedly. Try again."))
        eq(row(page(m), .test).detail.count, 2)
        eq(row(page(m), .test).detail.first, "Linux support did not turn on.")

        // The region claim fails.
        m = machine(facts(checked: true))
        _ = m.handle(.helperStarted)
        _ = m.handle(.debuggerSeen)
        _ = m.handle(.regionResult(held: false, failure: "mmap failed"))
        p = page(m)
        eq(row(p, .test).detail, ["Tuxedo could not reserve memory for Linux.", "mmap failed"])
    }

    static let allFailures: [ConnectFailure] = [
        .noPairing, .vpnMissing, .vpnNotConnected, .helperTimeout, .unreachable("x"), .cellularOnly("x"), .pairingRefused("x"),
        .helperUnavailable("why"), .scriptMissing, .externalTimeout(.stikDebug), .externalTimeout(.trollStore),
        .externalMissing(.stikDebug), .externalMissing(.trollStore), .jailbreakNotAllowed, .regionNotHeld(nil),
        .regionNotHeld("r"), .helperNotStarted, .prepareTimeout, .other("o"),
    ]

    static func failureTexts() {
        for failure in allFailures {
            for step in [SetupStep.check, .test] {
                let t = SetUpLinuxModel.failureText(failure, step: step, device: "iPad")
                expect(!t.lines.isEmpty, "\(failure) has text")
                expect(t.buttons.allSatisfy { !$0.title.isEmpty }, "\(failure) button titles")
                if let primary = t.primary { expect(t.buttons.contains(primary), "\(failure): the prominent button is one of its buttons") }
                expect(t.lines.allSatisfy { !$0.contains("iPhone") }, "\(failure) names the device in use")
            }
            let t = SetUpLinuxModel.failureText(failure, step: .check, device: "iPhone")
            expect(!t.buttons.contains { $0.action == .retryTest }, "\(failure): step 3 never runs the test")
        }
        for failure in [ConnectFailure.helperTimeout, .unreachable("x"), .cellularOnly("x"), .other("o"), .prepareTimeout] {
            expect(!SetUpLinuxModel.failureText(failure, step: .test, device: "iPhone").buttons.isEmpty, "\(failure) can be tried again")
        }
    }

    static func oneProminentButton() {
        var states: [ReadinessMachine] = []
        var m = machine(facts(paired: false)); states.append(m)
        _ = m.handle(.startPairing); states.append(m)
        _ = m.handle(.pairingFailed(.localNetworkRefused)); states.append(m)
        m = machine(facts(vpnConnected: false)); states.append(m)
        _ = m.handle(.runCheck(connectVPN: true)); states.append(m)
        _ = m.handle(.timerFired(.vpnConnect)); states.append(m)
        m = machine(facts(checked: true)); states.append(m)
        _ = m.handle(.attachTimeout); states.append(m)
        for s in states {
            let p = page(s)
            if let primary = p.primary {
                expect(!p.rows.contains { $0.buttons.contains(primary) }, "primary repeated: \(primary)")
            }
            if let cur = p.current, case .working = s.state(of: cur) {
                eq(p.primary?.action, cur == .allowPairing ? .openSettings : nil, "working \(cur)")
            }
        }
    }

    // MARK: Kill and return

    static func killAndReturn() {
        // Kill while pairing: the file was not saved, so step 1 starts again.
        var m = machine(facts(paired: false))
        _ = m.handle(.startPairing)
        eq(SetUpLinuxModel.resumeStep(afterKillIn: m), .allowPairing, "kill in step 1, no file")
        eq(page(SetUpLinuxModel.afterKill(m)).primary?.action, .startPairing)
        eq(row(page(SetUpLinuxModel.afterKill(m)), .allowPairing).state, .waiting, "the pairing in progress is gone")

        // Kill after the file was saved: the file survives; the next step is step 2.
        m = machine(facts(paired: false, vpnInstalled: false, vpnConnected: false))
        _ = m.handle(.startPairing)
        _ = m.handle(.pairingFinished)
        eq(SetUpLinuxModel.resumeStep(afterKillIn: m), .getVPN, "kill in step 2")

        // Kill in step 3: the check flag is saved only after it passed, so step 3 again.
        m = machine(facts(vpnConnected: false))
        _ = m.handle(.runCheck(connectVPN: true))
        eq(SetUpLinuxModel.resumeStep(afterKillIn: m), .check, "kill in step 3")
        m = machine(facts(vpnConnected: true))
        _ = m.handle(.runCheck(connectVPN: false))
        eq(m.check, .preparing)
        let again = SetUpLinuxModel.afterKill(m)
        eq(again.check, .idle, "the running check is gone")
        eq(again.facts.checked, false)

        // Kill in step 4 (check saved): step 4 again, the held region is gone.
        m = machine(facts(checked: true))
        _ = m.handle(.helperStarted)
        eq(SetUpLinuxModel.resumeStep(afterKillIn: m), .test, "kill in step 4")
        m = machine(facts(checked: true, ready: true))
        eq(m.setupComplete, true)
        let relaunched = SetUpLinuxModel.afterKill(m)
        eq(relaunched.setupComplete, false, "a new launch has no JIT")
        eq(SetUpLinuxModel.resumeStep(afterKillIn: m), .test, "done, then killed: step 4 runs again")
        eq(page(relaunched).mode, .steps)
        eq(row(page(relaunched), .allowPairing).stateWord, "Done")
        eq(relaunched.state(of: .check), .done)
        eq(row(page(relaunched), .test).stateWord, "Next", "the merged row waits for the test")

        // A saved check without a pairing file does not count.
        let orphan = SetUpLinuxModel.afterKill(machine(facts(paired: false, checked: true)))
        eq(orphan.facts.checked, false)
        eq(SetUpLinuxModel.resumeStep(afterKillIn: machine(facts(paired: false, checked: true))), .allowPairing)

        // Pair Again, then a kill: the distrust is saved, so the new process resumes at step 1.
        m = machine(facts(checked: true))
        _ = m.handle(.pairAgain)
        eq(m.state(of: .allowPairing), .waiting)
        eq(SetUpLinuxModel.afterKill(m).facts.distrusted, true, "the flag survives the kill")
        eq(SetUpLinuxModel.resumeStep(afterKillIn: m), .allowPairing, "step 1, no wasted failing round")
        eq(page(SetUpLinuxModel.afterKill(m)).primary?.action, .startPairing)
        // A new pairing clears it.
        _ = m.handle(.pairingFinished)
        eq(SetUpLinuxModel.afterKill(m).facts.distrusted, false)
        eq(SetUpLinuxModel.resumeStep(afterKillIn: m), .check)
        // A distrust of a file that is gone does not stay.
        eq(SetUpLinuxModel.afterKill(machine(facts(paired: false, checked: true))).facts.distrusted, false)
    }

    // MARK: Other ways

    static func otherWays() {
        var f = SetUpLinuxModel.OtherWaysFacts()
        var ways = SetUpLinuxModel.otherWays(f)
        eq(ways.map(\.title), ["Pair on this iPhone", "Use a Pairing File", "Use StikDebug", "Use TrollStore", "Use a Jailbreak"])
        eq(ways[0].detail, "No computer needed.")
        f.pairedOnDevice = true
        eq(SetUpLinuxModel.otherWays(f)[0].detail, "Paired on this iPhone.")
        f.pairedOnDevice = false; f.pairsOnDevice = false
        ways = SetUpLinuxModel.otherWays(f)
        eq(ways[0].detail, "Requires iOS 27 or later.")
        eq(ways[0].enabled, false)
        eq(ways[1].enabled, true, "a pairing file works on iOS 26")
        f.helper = .oldSystem
        ways = SetUpLinuxModel.otherWays(f)
        eq(ways[1].enabled, false, "no helper, no pairing file")
        eq(ways[2].enabled, true)
        f.method = .stikDebug
        eq(SetUpLinuxModel.otherWays(f)[2].done, true)
        eq(SetUpLinuxModel.otherWays(f)[3].done, false)
        f.debuggedAtLaunch = true
        eq(SetUpLinuxModel.otherWays(f)[4].done, true)
        eq(SetUpLinuxModel.otherWaysIntro, "Tuxedo needs special permission to run Linux. Choose how to give it to your device.")
        eq(SetUpLinuxModel.pairingFileSteps(device: "iPad").count, 3)
        eq(SetUpLinuxModel.jailbreakNote(jailbroken: false, debuggedAtLaunch: false, device: "iPad"), "No jailbreak was found on this iPad.")
        eq(SetUpLinuxModel.jailbreakNote(jailbroken: true, debuggedAtLaunch: false, device: "iPad"), nil)
    }

    // MARK: Per Start

    static func startTexts() {
        eq(SetUpLinuxModel.startSentence(.checking), "Checking Linux support.")
        eq(SetUpLinuxModel.startSentence(.connectingVPN(stalled: false)), "Connecting LocalDevVPN.")
        eq(SetUpLinuxModel.startSentence(.connectingVPN(stalled: true)), "LocalDevVPN did not come back.")
        eq(SetUpLinuxModel.startSentence(.waitingHelper), "Turning on Linux support.")
        eq(SetUpLinuxModel.startDetail(.waitingHelper), "This takes up to 90 seconds.")
        eq(SetUpLinuxModel.startSentence(.waitingExternal(.stikDebug)), "Waiting for StikDebug.")
        eq(SetUpLinuxModel.startSentence(.waitingExternal(.trollStore)), "Waiting for TrollStore.")
        eq(SetUpLinuxModel.startSentence(.idle), nil)
        eq(SetUpLinuxModel.startSentence(.ready), nil)
        eq(SetUpLinuxModel.startSentence(.preparing, device: "iPad"), "Preparing this iPad.")
        let active: [ConnectPhase] = [.checking, .connectingVPN(stalled: false), .preparing, .startingHelper, .waitingHelper,
                                      .waitingExternal(.stikDebug), .retrying(next: 2), .claimingRegion]
        for phase in active { expect(SetUpLinuxModel.startSentence(phase) != nil, "\(phase) has a sentence") }
    }

    // MARK: Words

    static func wording() {
        var texts: [String] = []
        func collect(_ p: SetUpLinuxPage) {
            texts += p.intro + p.headline
            for r in p.rows { texts += r.detail + [r.note].compactMap { $0 } + r.buttons.map(\.title) + [r.title] }
            texts += [p.primary?.title, p.secondary?.title].compactMap { $0 }
        }
        var envs = [env]
        for helper in [SetUpLinuxHelperState.missing, .liveContainer, .oldSystem, .simulator] { var e = env; e.helper = helper; envs.append(e) }
        var chip = env; chip.chipTooOld = true; envs.append(chip)
        var ios26 = env; ios26.pairsOnDevice = false; envs.append(ios26)
        for e in envs {
            for f in [facts(paired: false), facts(), facts(checked: true), facts(checked: true, ready: true), facts(method: .stikDebug)] {
                collect(page(machine(f), e))
            }
        }
        for kind in [PairingFailure.localNetworkRefused, .cannotAnnounce, .timedOut, .backgroundEnded, .failed, .fileNotSaved] {
            let t = SetUpLinuxModel.pairingFailure(kind)
            texts += t.lines + t.buttons.map(\.title)
        }
        for failure in allFailures {
            let t = SetUpLinuxModel.failureText(failure, step: .test, device: "iPhone")
            texts += t.lines + t.buttons.map(\.title)
        }
        for way in SetUpLinuxModel.otherWays(SetUpLinuxModel.OtherWaysFacts()) { texts += [way.title, way.detail] }
        texts += SetUpLinuxModel.pairingFileSteps(device: "iPhone") + SetUpLinuxModel.stikDebugSteps(device: "iPhone")
            + SetUpLinuxModel.trollStoreSteps + SetUpLinuxModel.jailbreakSteps + [SetUpLinuxModel.pairingFileFooter]
        for text in texts where !text.hasPrefix("Tuxedo's JIT") {
            let stripped = text.replacingOccurrences(of: "Allow JIT in Apps", with: "")
            expect(!stripped.contains("JIT"), "JIT in: \(text)")
            expect(!text.contains("Tuxedo Tools"), "Tools in: \(text)")
            expect(!text.contains("  "), "double space in: \(text)")
            expect(!text.hasPrefix(" ") && !text.hasSuffix(" "), "edge space in: \(text)")
        }
        expect(texts.count > 100, "the scan covered \(texts.count) texts")
    }
}
