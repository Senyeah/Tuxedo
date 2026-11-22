// SPDX-License-Identifier: GPL-2.0-or-later
import Foundation

// The pure core of the readiness model: no UIKit, no engine calls, no clock.
// It takes events and returns effects. Readiness.swift runs the effects off the main thread.
// Needs JITNetworkAdvice.swift (retry policy, problem kinds).

enum ConnectMethod: Equatable {
    case builtIn, stikDebug, trollStore, jailbreak
}

enum ExternalHelper: Equatable {
    case stikDebug, trollStore
}

/// What is true now. The runner refreshes it; the machine also updates the fields its own events change.
struct ReadinessFacts: Equatable {
    var hasPairing = false
    /// `tux.jit.checked`: the setup check passed for the pairing file on disk.
    var checked = false
    var vpnInstalled = false
    var vpnConnected = false
    /// `JITBootstrap.ready`: this launch has JIT.
    var launchReady = false
    var canGrantOwnJIT = false
    var method = ConnectMethod.builtIn
    /// Why the built-in helper cannot run here, or nil.
    var helperUnavailable: String?
    var network = NetworkSituation.wifi
}

enum SilentCheck: Equatable {
    case ready, needsSetup, unknown
}

extension ReadinessFacts {
    /// No side effect, no waiting: only reads these facts.
    var silentCheck: SilentCheck {
        if launchReady { return .ready }
        if method == .builtIn, !hasPairing, !canGrantOwnJIT { return .needsSetup }
        return .unknown
    }
}

enum ConnectAction: Equatable {
    case tryAgain, openLocalDevVPN, getLocalDevVPN, setUp, pairAgain, cancelStart
}

/// Why connecting failed. The text stays with the screen; the payload keeps the helper's own words for `JITNetworkAdvice`.
enum ConnectFailure: Equatable {
    case noPairing
    case vpnMissing
    case vpnNotConnected
    case helperTimeout
    case unreachable(String)
    case cellularOnly(String)
    case pairingRefused(String)
    case helperUnavailable(String)
    case scriptMissing
    case externalTimeout(ExternalHelper)
    case externalMissing(ExternalHelper)
    case jailbreakNotAllowed
    case regionNotHeld(String?)
    case other(String)

    static func classify(helperMessage: String, situation: NetworkSituation) -> ConnectFailure {
        switch JITConnectionProblem(helperMessage: helperMessage) {
        case .pairing?: return .pairingRefused(helperMessage)
        case .unreachable?: return situation == .cellularOnly ? .cellularOnly(helperMessage) : .unreachable(helperMessage)
        case nil: return .other(helperMessage)
        }
    }

    var actions: [ConnectAction] {
        switch self {
        case .noPairing: return [.setUp, .cancelStart]
        case .pairingRefused: return [.pairAgain, .cancelStart]
        case .vpnMissing: return [.getLocalDevVPN, .cancelStart]
        case .helperUnavailable, .scriptMissing, .jailbreakNotAllowed, .externalMissing: return [.cancelStart]
        default: return [.tryAgain, .openLocalDevVPN, .cancelStart]
        }
    }

    /// A failure of the attach itself: a retry checks the setup first when the check never passed.
    var isAttachFailure: Bool {
        switch self {
        case .helperTimeout, .unreachable, .cellularOnly, .pairingRefused, .other, .regionNotHeld: return true
        default: return false
        }
    }
}

enum PairingFailure: Equatable {
    case localNetworkRefused, cannotAnnounce, timedOut, fileNotSaved, failed

    /// From the message `OnDevicePairing` reports.
    static func classify(_ message: String) -> PairingFailure {
        let text = message.lowercased()
        if text.contains("announce") { return .cannotAnnounce }
        if text.contains("local network") { return .localNetworkRefused }
        if text.contains("timed out") { return .timedOut }
        if text.contains("could not save") { return .fileNotSaved }
        return .failed
    }
}

enum ReadinessTimer: Hashable {
    case vpnReturn, vpnConnect, retry
}

enum ReadinessEffect: Equatable {
    case startPairing, cancelPairing
    case openLocalDevVPN
    case pollVPN(Bool)
    case startTimer(ReadinessTimer, seconds: Double)
    case cancelTimer(ReadinessTimer)
    case prepare
    case enableHelper(attempt: Int)
    case requestExternal(ExternalHelper)
    case watchAttach(seconds: Double)
    case stopWatch
    case claimRegion
    case persistChecked(Bool)
    case resetSupportFiles
    case pollSetupFacts(Bool)
}

enum ConnectOrigin: Equatable {
    /// The Start cover.
    case start
    /// Step 4 of Set Up Linux.
    case setup
    /// The present JIT walkthrough, Settings and Home rows.
    case walkthrough
}

struct ConnectOptions: Equatable {
    var origin = ConnectOrigin.start
    /// Open LocalDevVPN first when it is installed and not connected.
    var connectVPN = true
    /// Use this method, not the one the facts name.
    var method: ConnectMethod?
}

enum ConnectPhase: Equatable {
    case idle
    case checking
    case connectingVPN(stalled: Bool)
    case preparing
    case startingHelper
    case waitingHelper
    case waitingExternal(ExternalHelper)
    case retrying(next: Int)
    case claimingRegion
    case ready
    case cancelled
    case failed(ConnectFailure)

    var isActive: Bool {
        switch self {
        case .idle, .ready, .cancelled, .failed: return false
        default: return true
        }
    }
}

enum PairingActivity: Equatable {
    case idle, working, failed(PairingFailure)
}

enum CheckActivity: Equatable {
    case idle
    case connecting(stalled: Bool)
    case preparing
    case retrying(next: Int)
    case resetting
    case failed(ConnectFailure)
}

enum SetupStep: Int, CaseIterable {
    case allowPairing, getVPN, check, test
}

enum StepProblem: Equatable {
    case pairing(PairingFailure)
    case connect(ConnectFailure)
}

enum StepState: Equatable {
    case waiting, working, done
    case needsAttention(StepProblem)
}

enum PrepareOutcome: Equatable {
    case passed
    case failed(String)
}

enum ReadinessEvent: Equatable {
    case facts(ReadinessFacts)

    // Connect at Start (and the attach of Set Up Linux).
    case beginConnect(ConnectOptions)
    case cancelConnect
    case retryConnect
    case appLeft, appActive
    case timerFired(ReadinessTimer)
    case externalRequested(ExternalHelper)
    case externalMissing(ExternalHelper)
    case attachRefused(ConnectFailure)
    case helperStarted
    case helperReply(success: Bool, message: String)
    case helperFailed(String)
    /// CS_DEBUGGED seen while the launch is not ready.
    case debuggerSeen
    /// Once at launch, where the device can make the region itself or a debugger is already there.
    case launchClaim
    case attachTimeout
    case regionResult(held: Bool, failure: String?)

    // Set Up Linux.
    case setupOpened, setupClosed
    case startPairing, cancelPairing
    /// `OnDevicePairing` started or stopped by itself (the walkthrough drives it directly): no effect.
    case pairingStarted, pairingStopped
    case pairingFinished
    case pairingFailed(PairingFailure)
    case pairAgain
    case runCheck(connectVPN: Bool)
    case prepareDone(PrepareOutcome)
    case resetSupport
    case resetDone(success: Bool)
}

struct ReadinessMachine: Equatable {
    static let helperSeconds = 90.0
    static let externalSeconds = 60.0
    static let vpnReturnSeconds = 20.0
    static let vpnConnectSeconds = 60.0
    /// Try Again taps after which Set Up Linux offers "Reset Support Files".
    static let resetAfterTries = 2

    var facts: ReadinessFacts

    // Connect.
    private(set) var connect = ConnectPhase.idle
    private(set) var options = ConnectOptions()
    /// Automatic attempt inside one try (the cellular retries).
    private(set) var attempt = 1
    /// Try Again taps, kept across tries.
    private(set) var tries = 0
    /// An attach request left (helper request or hand-off): a cancel cannot take it back.
    private(set) var attachSent = false
    private var vpnLeft = false
    private var ownGrantTried = false
    private var debuggerClaimTried = false
    private var retryTarget = RetryTarget.attach
    private var claimReason = ClaimReason.signal
    private var lastAttachFailed = false

    // Setup.
    private(set) var setupOpen = false
    private(set) var pairing = PairingActivity.idle
    private(set) var check = CheckActivity.idle
    /// "Pair Again": the file on disk is no longer trusted until a new pairing finishes.
    private(set) var pairingDistrusted = false
    private var checkRetryAttempt = 1

    private enum RetryTarget { case attach, prepare, check }
    private enum ClaimReason { case ownGrant, afterAttach, signal }

    /// This launch has JIT (set by the region claim, by a late attach too).
    var launchReady: Bool { facts.launchReady }

    init(facts: ReadinessFacts = ReadinessFacts()) { self.facts = facts }

    // MARK: Derived

    func state(of step: SetupStep) -> StepState {
        switch step {
        case .allowPairing:
            if facts.hasPairing && !pairingDistrusted { return .done }
            switch pairing {
            case .working: return .working
            case .failed(let kind): return .needsAttention(.pairing(kind))
            case .idle: return .waiting
            }
        case .getVPN:
            return facts.vpnInstalled || facts.vpnConnected ? .done : .waiting
        case .check:
            if facts.checked { return .done }
            switch check {
            case .idle: return .waiting
            case .connecting(let stalled): return stalled ? .needsAttention(.connect(.vpnNotConnected)) : .working
            case .preparing, .retrying, .resetting: return .working
            case .failed(let failure): return .needsAttention(.connect(failure))
            }
        case .test:
            if facts.launchReady { return .done }
            guard options.origin != .start else { return .waiting }
            if case .failed(let failure) = connect { return .needsAttention(.connect(failure)) }
            return connect.isActive ? .working : .waiting
        }
    }

    var setupComplete: Bool { SetupStep.allCases.allSatisfy { state(of: $0) == .done } }
    var showsResetSupport: Bool { tries >= Self.resetAfterTries }
    var busy: Bool { connect.isActive }

    // MARK: Events

    mutating func handle(_ event: ReadinessEvent) -> [ReadinessEffect] {
        var out: [ReadinessEffect] = []
        switch event {
        case .facts(let new):
            out += updateFacts(new)
        case .beginConnect(let opts):
            out += begin(opts)
        case .cancelConnect:
            out += cancel()
        case .retryConnect:
            out += retry()
        case .appLeft:
            if case .connectingVPN = connect { vpnLeft = true }
            if case .connecting = check { vpnLeft = true }
        case .appActive:
            out += appReturned()
        case .timerFired(let timer):
            out += timerFired(timer)
        case .externalRequested(let kind):
            if connect == .startingHelper {
                connect = .waitingExternal(kind)
                attachSent = true
                out.append(.watchAttach(seconds: Self.externalSeconds))
            }
        case .externalMissing(let kind):
            if connect == .startingHelper { out += fail(.externalMissing(kind)) }
        case .attachRefused(let failure):
            if connect == .startingHelper { out += fail(failure) }
        case .helperStarted:
            if connect == .startingHelper {
                connect = .waitingHelper
                out.append(.watchAttach(seconds: Self.helperSeconds))
            }
        case .helperReply(let success, let message):
            if !success { out += helperFailure(message, mayRetry: true) }
        case .helperFailed(let message):
            out += helperFailure(message, mayRetry: false)
        case .debuggerSeen:
            out += debuggerSeen()
        case .launchClaim:
            if connect == .idle, !debuggerClaimTried {
                debuggerClaimTried = true
                claimReason = .signal
                out.append(.claimRegion)
            }
        case .attachTimeout:
            out += attachTimeout()
        case .regionResult(let held, let failure):
            out += regionResult(held: held, failure: failure)
        case .setupOpened:
            setupOpen = true
            out.append(.pollSetupFacts(true))
            out += autoAdvance()
        case .setupClosed:
            setupOpen = false
            out.append(.pollSetupFacts(false))
        case .startPairing:
            if pairing != .working {
                pairing = .working
                out.append(.startPairing)
            }
        case .cancelPairing:
            if pairing == .working { pairing = .idle; out.append(.cancelPairing) }
        case .pairingStarted:
            if pairing != .working { pairing = .working }
        case .pairingStopped:
            if pairing == .working { pairing = .idle }
        case .pairingFinished:
            pairing = .idle
            pairingDistrusted = false
            facts.hasPairing = true
            facts.checked = false
            check = .idle
            out.append(.persistChecked(false))
            out += autoAdvance()
        case .pairingFailed(let kind):
            if pairing == .working { pairing = .failed(kind) }
        case .pairAgain:
            pairingDistrusted = true
            pairing = .idle
            facts.checked = false
            check = .idle
            if connect != .ready { connect = .idle }
            out.append(.persistChecked(false))
        case .runCheck(let connectVPN):
            out += runCheck(connectVPN: connectVPN)
        case .prepareDone(let outcome):
            out += prepareDone(outcome)
        case .resetSupport:
            if !connect.isActive, check != .resetting {
                facts.checked = false
                check = .resetting
                if connect != .ready { connect = .idle }
                out += [.persistChecked(false), .resetSupportFiles]
            }
        case .resetDone(let success):
            if check == .resetting {
                check = .idle
                if success {
                    tries = 0
                    out += autoAdvance()
                }
            }
        }
        return out
    }

    // MARK: Connect

    private mutating func begin(_ opts: ConnectOptions) -> [ReadinessEffect] {
        guard !connect.isActive else { return [] }   // a second helper would stay attached and slow the machine
        options = opts
        return startFlow()
    }

    private mutating func startFlow() -> [ReadinessEffect] {
        attempt = 1
        attachSent = false
        vpnLeft = false
        debuggerClaimTried = false
        if facts.launchReady {
            connect = .ready
            return []
        }
        connect = .checking
        if facts.silentCheck == .needsSetup, (options.method ?? facts.method) == .builtIn {
            return fail(.noPairing)
        }
        if facts.canGrantOwnJIT, !ownGrantTried {
            ownGrantTried = true
            claimReason = .ownGrant
            connect = .claimingRegion
            return [.claimRegion]
        }
        return dispatchMethod()
    }

    private mutating func dispatchMethod() -> [ReadinessEffect] {
        switch options.method ?? facts.method {
        case .builtIn:
            if let reason = facts.helperUnavailable { return fail(.helperUnavailable(reason)) }
            if !facts.hasPairing || pairingDistrusted && options.origin == .start { return fail(.noPairing) }
            if options.connectVPN {
                if !facts.vpnInstalled && !facts.vpnConnected { return fail(.vpnMissing) }
                if !facts.vpnConnected {
                    connect = .connectingVPN(stalled: false)
                    return [.openLocalDevVPN, .pollVPN(true), .startTimer(.vpnReturn, seconds: Self.vpnReturnSeconds)]
                }
            }
            return attach()
        case .stikDebug:
            connect = .startingHelper
            return [.requestExternal(.stikDebug)]
        case .trollStore:
            connect = .startingHelper
            return [.requestExternal(.trollStore)]
        case .jailbreak:
            return fail(.jailbreakNotAllowed)
        }
    }

    private mutating func attach() -> [ReadinessEffect] {
        if !facts.checked, lastAttachFailed, (options.method ?? facts.method) == .builtIn {
            // Try Again after a failed attach runs the check first.
            lastAttachFailed = false
            connect = .preparing
            retryTarget = .attach
            return [.prepare]
        }
        connect = .startingHelper
        attachSent = true
        return [.enableHelper(attempt: attempt)]
    }

    private mutating func fail(_ failure: ConnectFailure) -> [ReadinessEffect] {
        connect = .failed(failure)
        lastAttachFailed = failure.isAttachFailure
        return [.stopWatch, .pollVPN(checkConnecting), .cancelTimer(.vpnReturn), .cancelTimer(.retry)]
    }

    private var checkConnecting: Bool {
        if case .connecting = check { return true }
        return false
    }

    private mutating func cancel() -> [ReadinessEffect] {
        guard connect.isActive else { return [] }
        let wasClaiming = connect == .claimingRegion
        connect = .cancelled
        // A late attach still reaches `debuggerSeen` and makes the launch ready; a claim in flight cannot be stopped.
        debuggerClaimTried = wasClaiming
        return [.stopWatch, .pollVPN(false), .cancelTimer(.vpnReturn), .cancelTimer(.retry)]
    }

    private mutating func retry() -> [ReadinessEffect] {
        switch connect {
        case .failed, .cancelled:
            tries += 1
            return startFlow()
        default:
            return []
        }
    }

    private mutating func appReturned() -> [ReadinessEffect] {
        switch connect {
        case .connectingVPN where vpnLeft:
            // Back from LocalDevVPN: go on with the helper, connected or not (the helper's own error then explains).
            return [.pollVPN(false), .cancelTimer(.vpnReturn)] + attach()
        default:
            break
        }
        if case .connecting = check, vpnLeft {
            check = .preparing
            retryTarget = .check
            return [.pollVPN(false), .cancelTimer(.vpnConnect), .prepare]
        }
        return []
    }

    private mutating func timerFired(_ timer: ReadinessTimer) -> [ReadinessEffect] {
        switch timer {
        case .vpnReturn:
            if case .connectingVPN(false) = connect { connect = .connectingVPN(stalled: true) }
        case .vpnConnect:
            if case .connecting(false) = check { check = .connecting(stalled: true) }
        case .retry:
            if case .retrying = connect {
                attempt += 1
                if retryTarget == .prepare {
                    connect = .preparing
                    return [.prepare]
                }
                connect = .startingHelper
                attachSent = true
                return [.enableHelper(attempt: attempt)]
            }
            if case .retrying = check {
                check = .preparing
                return [.prepare]
            }
        }
        return []
    }

    private mutating func helperFailure(_ message: String, mayRetry: Bool) -> [ReadinessEffect] {
        switch connect {
        case .startingHelper, .waitingHelper:
            let failure = ConnectFailure.classify(helperMessage: message, situation: facts.network)
            if mayRetry, let problem = JITConnectionProblem(helperMessage: message),
               case .retry(let wait) = JITRetryPolicy.decision(situation: facts.network, problem: problem, attempt: attempt) {
                connect = .retrying(next: attempt + 1)
                retryTarget = .attach
                return [.stopWatch, .startTimer(.retry, seconds: wait)]
            }
            return fail(failure)
        default:
            return []   // already attached, cancelled or failed: the first result counts
        }
    }

    private mutating func debuggerSeen() -> [ReadinessEffect] {
        switch connect {
        case .startingHelper, .waitingHelper, .waitingExternal, .retrying:
            claimReason = .afterAttach
            connect = .claimingRegion
            debuggerClaimTried = true
            return [.stopWatch, .cancelTimer(.retry), .claimRegion]
        case .idle, .cancelled, .failed, .checking, .connectingVPN, .preparing:
            guard !debuggerClaimTried, !facts.launchReady else { return [] }
            debuggerClaimTried = true
            claimReason = .signal
            return [.claimRegion]
        case .claimingRegion, .ready:
            return []
        }
    }

    private mutating func attachTimeout() -> [ReadinessEffect] {
        switch connect {
        case .waitingHelper: return fail(.helperTimeout)
        case .waitingExternal(let kind): return fail(.externalTimeout(kind))
        default: return []
        }
    }

    private mutating func regionResult(held: Bool, failure: String?) -> [ReadinessEffect] {
        if held {
            facts.launchReady = true
            lastAttachFailed = false
            switch connect {
            case .claimingRegion, .failed, .checking, .connectingVPN, .preparing, .retrying, .startingHelper,
                 .waitingHelper, .waitingExternal:
                connect = .ready
            case .idle, .cancelled, .ready:
                break
            }
            return [.stopWatch, .pollVPN(false), .cancelTimer(.vpnReturn), .cancelTimer(.retry)] + autoAdvance()
        }
        guard connect == .claimingRegion else { return [] }
        if claimReason == .ownGrant { return dispatchMethod() }
        // `held` already counts a device that runs code without the region (MAP_JIT works), so this is a real refusal.
        return fail(.regionNotHeld(failure))
    }

    // MARK: Setup

    private mutating func updateFacts(_ new: ReadinessFacts) -> [ReadinessEffect] {
        let wasLive = facts.launchReady
        var merged = new
        // The machine owns what its own events set until the disk and the process say the same.
        merged.launchReady = new.launchReady || wasLive
        facts = merged
        var out: [ReadinessEffect] = []
        // After the app left for LocalDevVPN, the return (`appActive`) goes on; a helper started from the background would fail.
        if case .connectingVPN = connect, facts.vpnConnected, !vpnLeft {
            out += [.pollVPN(checkConnecting), .cancelTimer(.vpnReturn)] + attach()
        }
        if case .connecting = check, facts.vpnConnected, !vpnLeft {
            check = .preparing
            retryTarget = .check
            out += [.pollVPN(false), .cancelTimer(.vpnConnect), .prepare]
        }
        if facts.launchReady, connect.isActive {
            connect = .ready
            out += [.stopWatch, .cancelTimer(.retry), .cancelTimer(.vpnReturn)]
        }
        return out + autoAdvance()
    }

    private mutating func runCheck(connectVPN: Bool) -> [ReadinessEffect] {
        guard facts.hasPairing, !pairingDistrusted else { return [] }
        switch check {
        case .idle, .failed: break
        default: return []
        }
        checkRetryAttempt = 1
        if connectVPN, facts.vpnInstalled, !facts.vpnConnected {
            vpnLeft = false
            check = .connecting(stalled: false)
            return [.openLocalDevVPN, .pollVPN(true), .startTimer(.vpnConnect, seconds: Self.vpnConnectSeconds)]
        }
        check = .preparing
        retryTarget = .check
        return [.prepare]
    }

    private mutating func prepareDone(_ outcome: PrepareOutcome) -> [ReadinessEffect] {
        let forConnect = connect == .preparing
        let forCheck = check == .preparing
        switch outcome {
        case .passed:
            facts.checked = true
            var out: [ReadinessEffect] = [.persistChecked(true)]
            if forCheck { check = .idle }
            if forConnect { out += attach() }
            return out + autoAdvance()
        case .failed(let message):
            guard forConnect || forCheck else { return [] }
            let failure = ConnectFailure.classify(helperMessage: message, situation: facts.network)
            let try_ = forConnect ? attempt : checkRetryAttempt
            if let problem = JITConnectionProblem(helperMessage: message),
               case .retry(let wait) = JITRetryPolicy.decision(situation: facts.network, problem: problem, attempt: try_) {
                if forConnect {
                    connect = .retrying(next: attempt + 1)
                    retryTarget = .prepare
                } else {
                    check = .retrying(next: checkRetryAttempt + 1)
                    checkRetryAttempt += 1
                }
                return [.startTimer(.retry, seconds: wait)]
            }
            if forConnect { return fail(failure) }
            check = .failed(failure)
            return []
        }
    }

    /// Each step starts when the one before is done. Only while the Set Up Linux page is open.
    private mutating func autoAdvance() -> [ReadinessEffect] {
        guard setupOpen, state(of: .allowPairing) == .done else { return [] }
        var out: [ReadinessEffect] = []
        // No button is needed when LocalDevVPN is connected already.
        if check == .idle, !facts.checked, facts.vpnConnected { out += runCheck(connectVPN: false) }
        if facts.checked, !facts.launchReady, connect == .idle || connect == .cancelled && options.origin != .setup {
            out += begin(ConnectOptions(origin: .setup, connectVPN: false, method: .builtIn))
        }
        return out
    }
}
