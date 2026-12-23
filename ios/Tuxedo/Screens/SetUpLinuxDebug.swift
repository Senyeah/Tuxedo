// SPDX-License-Identifier: GPL-2.0-or-later
#if DEBUG
import SwiftUI

/// Debug builds only: launch environment that puts the Set Up Linux page in a state, for repeatable screenshots.
/// The simulator has no helper, pairing or LocalDevVPN, so each state is the real `ReadinessMachine` driven by the events
/// the engine would send; only those events are made up.
///   TUX_SETUP=NAME   opens the page in the state NAME (below). Not set: the page shows the real device state.
///   TUX_SETUP_REFUSE=1  Start finds Linux not set up (use with TUX_UI_DRIVE="start NAME"): the refused-Start path
///   TUX_SETUP_DELAY=SECONDS  waits that long before opening (default 1.5), so Settings can be up first
///   TUX_SETUP_LIVE=1  opens the page on the real device state
///   TUX_SETUP_ROUTE=other|file|stik|troll|jail   push that page on top
///   TUX_SETUP_WAYS=default|ios26|stik|nohelper   the facts of "Other Ways to Allow Linux"
/// States: fresh pairing pairing-code pairing-limited pairing-fail-network|announce|timeout|background|failed|save
///   vpn connect connecting stalled preparing check-unreachable check-cellular check-retrying check-closed check-slow check-notice
///   test test-fail test-reset test-nostart test-region test-cellular done other-stik
///   ns-chip ns-ios26 ns-old ns-livecontainer ns-nohelper
enum SetUpLinuxDebug {
    private static var env: [String: String] { ProcessInfo.processInfo.environment }

    static var name: String? { env["TUX_SETUP"] }

    static var route: [SetUpLinuxView.Route] {
        switch env["TUX_SETUP_ROUTE"] {
        case "other": return [.otherWays]
        case "file": return [.otherWays, .pairingFile]
        case "stik": return [.otherWays, .stikDebug]
        case "troll": return [.otherWays, .trollStore]
        case "jail": return [.otherWays, .jailbreak]
        default: return []
        }
    }

    /// Opens the page; called from `ScreensDebug.start`.
    static func start() {
        // The simulator has its own JIT region, so Start never refuses there: this makes the probe say "not set up".
        if env["TUX_SETUP_REFUSE"] != nil {
            Task { @MainActor in
                MachinesController.shared.probe.isLive = { false }
                MachinesController.shared.probe.needsSetup = { true }
            }
        }
        guard name != nil || env["TUX_SETUP_ROUTE"] != nil || env["TUX_SETUP_LIVE"] != nil else { return }
        Task { @MainActor in
            try? await Task.sleep(nanoseconds: UInt64((Double(env["TUX_SETUP_DELAY"] ?? "") ?? 1.5) * 1e9))
            JITCoordinator.shared.showSetup = true
        }
    }

    static var otherWays: SetUpLinuxModel.OtherWaysFacts? {
        guard let kind = env["TUX_SETUP_WAYS"] else { return nil }
        var f = SetUpLinuxModel.OtherWaysFacts()
        f.device = Device.name
        switch kind {
        case "ios26": f.pairsOnDevice = false
        case "stik": f.method = .stikDebug; f.stikDebugInstalled = true
        case "nohelper": f.helper = .oldSystem; f.pairsOnDevice = false
        default: break
        }
        return f
    }

    @MainActor static let fixture: SetUpLinuxSnapshot? = name.flatMap(make)

    // MARK: States

    private static func facts(paired: Bool = true, checked: Bool = false, vpnInstalled: Bool = true, vpnConnected: Bool = true,
                              ready: Bool = false, method: ConnectMethod = .builtIn,
                              network: NetworkSituation = .wifi) -> ReadinessFacts {
        var f = ReadinessFacts()
        f.hasPairing = paired; f.checked = checked; f.vpnInstalled = vpnInstalled; f.vpnConnected = vpnConnected
        f.launchReady = ready; f.regionHeld = ready; f.method = method; f.network = network
        return f
    }

    private static func machine(_ f: ReadinessFacts, _ events: [ReadinessEvent] = []) -> ReadinessMachine {
        var m = ReadinessMachine(facts: f)
        _ = m.handle(.setupOpened)
        for e in events { _ = m.handle(e) }
        return m
    }

    private static let timeout = "Timed out connecting to 10.7.0.1:49152"

    @MainActor private static func make(_ name: String) -> SetUpLinuxSnapshot? {
        var env = SetUpLinuxEnvironment()
        env.device = Device.name
        var pairing = SetUpLinuxPairingView()
        let m: ReadinessMachine
        func failedPairing(_ kind: PairingFailure) -> ReadinessMachine {
            machine(facts(paired: false), [.startPairing, .pairingFailed(kind)])
        }
        switch name {
        case "fresh": m = machine(facts(paired: false, vpnInstalled: false, vpnConnected: false))
        case "pairing": m = machine(facts(paired: false), [.startPairing])
        case "pairing-code": m = machine(facts(paired: false), [.startPairing]); pairing.code = "482196"; pairing.notifies = true
        case "pairing-limited": m = machine(facts(paired: false), [.startPairing]); pairing.backgroundLimited = true
        case "pairing-fail-network": m = failedPairing(.localNetworkRefused)
        case "pairing-fail-announce": m = failedPairing(.cannotAnnounce)
        case "pairing-fail-timeout": m = failedPairing(.timedOut)
        case "pairing-fail-background": m = failedPairing(.backgroundEnded)
        case "pairing-fail-failed": m = failedPairing(.failed)
        case "pairing-fail-save": m = failedPairing(.fileNotSaved)
        case "vpn": m = machine(facts(vpnInstalled: false, vpnConnected: false))
        case "connect": m = machine(facts(vpnConnected: false))
        case "connecting": m = machine(facts(vpnConnected: false), [.runCheck(connectVPN: true)])
        case "stalled": m = machine(facts(vpnConnected: false), [.runCheck(connectVPN: true), .timerFired(.vpnConnect)])
        case "preparing": m = machine(facts())
        case "check-unreachable": m = machine(facts(), [.prepareDone(.failed(timeout))])
        case "check-cellular":
            m = machine(facts(network: .cellularOnly), [.prepareDone(.failed(timeout)), .timerFired(.checkRetry),
                                                        .prepareDone(.failed(timeout)), .timerFired(.checkRetry),
                                                        .prepareDone(.failed(timeout))])
        case "check-retrying": m = machine(facts(network: .cellularOnly), [.prepareDone(.failed(timeout))])
        case "check-closed": m = machine(facts(), [.prepareDone(.failed("connection reset by peer"))])
        case "check-slow": m = machine(facts(), [.timerFired(.prepareStall)])
        case "check-notice": m = machine(facts(), [.timerFired(.prepareNotice)])
        case "test": m = machine(facts(checked: true), [.helperStarted])
        case "test-fail": m = machine(facts(checked: true), [.helperStarted, .attachTimeout])
        case "test-reset":
            m = machine(facts(checked: true), [.helperStarted, .attachTimeout, .retryConnect, .helperStarted, .attachTimeout,
                                               .retryConnect, .helperStarted, .attachTimeout])
        case "test-nostart": m = machine(facts(checked: true), [.timerFired(.helperStart)])
        case "test-region": m = machine(facts(checked: true), [.helperStarted, .debuggerSeen, .regionResult(held: false, failure: "The region could not be reserved.")])
        case "test-cellular": m = machine(facts(checked: true, network: .cellularOnly), [.helperStarted, .helperReply(success: false, message: timeout)])
        case "done": m = machine(facts(checked: true, ready: true))
        case "other-stik": m = machine(facts(paired: false, method: .stikDebug))
        case "ns-chip": m = machine(facts()); env.chipTooOld = true
        case "ns-ios26": m = machine(facts(paired: false)); env.pairsOnDevice = false
        case "ns-old": m = machine(facts(paired: false)); env.helper = .oldSystem
        case "ns-livecontainer": m = machine(facts(paired: false)); env.helper = .liveContainer
        case "ns-nohelper": m = machine(facts(paired: false)); env.helper = .missing
        default: return nil
        }
        // The fixtures allow notifications, as the engine asks for them at Start Pairing.
        return SetUpLinuxSnapshot(machine: m, env: env, pairing: pairing, deadline: name.hasPrefix("pairing") ? Date().addingTimeInterval(252) : nil)
    }
}
#endif
