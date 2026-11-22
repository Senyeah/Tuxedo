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
    /// The region is held (or a claim found the device runs code without one). `launchReady` alone may be CS_DEBUGGED only.
    var regionHeld = false
    var canGrantOwnJIT = false
    var method = ConnectMethod.builtIn
    /// Why the built-in helper cannot run here, or nil.
    var helperUnavailable: String?
    var network = NetworkSituation.wifi
    /// `tux.jit.distrusted`: Pair Again was chosen and no new pairing is saved yet.
    var distrusted = false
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
    /// The helper request never started (no `helperStarted` in `helperStartSeconds`).
    case helperNotStarted
    /// The setup check never answered (`prepareSeconds`).
    case prepareTimeout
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
        case .helperTimeout, .helperNotStarted, .prepareTimeout, .unreachable, .cellularOnly, .pairingRefused, .other, .regionNotHeld: return true
        default: return false
        }
    }
}

enum PairingFailure: Equatable {
    case localNetworkRefused, cannotAnnounce, timedOut, backgroundEnded, fileNotSaved, failed

    /// From the message `OnDevicePairing` reports.
    static func classify(_ message: String) -> PairingFailure {
        let text = message.lowercased()
        if text.contains("announce") { return .cannotAnnounce }
        if text.contains("local network") { return .localNetworkRefused }
        if text.contains("timed out") { return .timedOut }
        if text.contains("ios stopped") { return .backgroundEnded }
        if text.contains("could not save") { return .fileNotSaved }
        return .failed
    }
}

enum ReadinessTimer: Hashable {
    case vpnReturn, vpnConnect, retry, checkRetry, helperStart, prepareStall, prepareNotice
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
    case persistDistrusted(Bool)
    case resetSupportFiles
    case pollSetupFacts(Bool)
}

extension ReadinessEffect {
    /// The effect starts work that leaves the machine (a request, a hand-off, a claim): a Try Again that makes none is not a try.
    var sendsRequest: Bool {
        switch self {
        case .enableHelper, .prepare, .requestExternal, .openLocalDevVPN, .claimRegion: return true
        default: return false
        }
    }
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
    case connectRequested // connect() was called; beginConnect follows after a refresh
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
    /// No `helperStarted` in this time: the request is late or lost.
    static let helperStartSeconds = 30.0
    /// The check is slow (nobody measured it): the page says so at `prepareNoticeSeconds` and gives up waiting at `prepareSeconds`.
    static let prepareSeconds = 600.0
    static let prepareNoticeSeconds = 90.0
    /// Try Again taps after which Set Up Linux offers "Reset Support Files".
    static let resetAfterTries = 2

    var facts: ReadinessFacts

    // Connect.
    private(set) var connect = ConnectPhase.idle
    /// connect() was asked and its begin has not arrived; a cancel in between cancels the begin.
    private(set) var connectPending = false
    private var cancelledBeforeBegin = false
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
    /// A helper request was sent and has not answered: a retry must not start a second one.
    private var helperAlive = false
    /// The helper reported `started` for the request that is out.
    private var helperStartedSeen = false
    /// A check request is out. Only one is ever out; its answer, however late, is the answer.
    private var prepareOut = false
    /// The request that is out belongs to an older pairing: its answer is dropped.
    private var prepareStale = false
    /// The check is slow: the page says "this can take a few minutes".
    private(set) var prepareSlow = false
    /// A connect asked while the check ran: it goes on when the check ends.
    private var deferredConnect = false
    /// Stall timers that run now (see `handle`).
    private var stallTimers = Set<ReadinessTimer>()

    // Setup.
    private(set) var setupOpen = false
    private(set) var pairing = PairingActivity.idle
    private(set) var check = CheckActivity.idle
    /// "Pair Again": the file on disk is no longer trusted until a new pairing finishes (saved: `tux.jit.distrusted`).
    var pairingDistrusted: Bool { facts.distrusted }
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
    /// The setup check, or a reset of its files, is running.
    var checkBusy: Bool {
        switch check {
        case .connecting, .preparing, .retrying, .resetting: return true
        case .idle, .failed: return false
        }
    }

    // MARK: Events

    /// Runs the event, then keeps the stall timers and a deferred connect in step with the state, whatever ended a state.
    mutating func handle(_ event: ReadinessEvent) -> [ReadinessEffect] {
        if case .timerFired(let timer) = event { stallTimers.remove(timer) }
        var out = handleCore(event)
        // A connect that waited for the check goes on, or fails with the check's failure.
        if deferredConnect, !checkBusy {
            deferredConnect = false
            if connect == .checking {
                if case .failed(let failure) = check { out += fail(failure) } else { out += startFlow() }
            }
        }
        let waiting = prepareOut && (connect == .preparing || check == .preparing)
        if waiting, !stallTimers.contains(.prepareStall) {
            stallTimers.formUnion([.prepareStall, .prepareNotice])
            prepareSlow = false
            out += [.startTimer(.prepareStall, seconds: Self.prepareSeconds), .startTimer(.prepareNotice, seconds: Self.prepareNoticeSeconds)]
        } else if !waiting, stallTimers.contains(.prepareStall) || stallTimers.contains(.prepareNotice) || prepareSlow {
            stallTimers.subtract([.prepareStall, .prepareNotice])
            prepareSlow = false
            out += [.cancelTimer(.prepareStall), .cancelTimer(.prepareNotice)]
        }
        let helperWaiting = connect == .startingHelper && helperAlive
        if helperWaiting, !stallTimers.contains(.helperStart) {
            stallTimers.insert(.helperStart)
            out.append(.startTimer(.helperStart, seconds: Self.helperStartSeconds))
        } else if !helperWaiting, stallTimers.contains(.helperStart) {
            stallTimers.remove(.helperStart)
            out.append(.cancelTimer(.helperStart))
        }
        return out
    }

    private mutating func handleCore(_ event: ReadinessEvent) -> [ReadinessEffect] {
        var out: [ReadinessEffect] = []
        switch event {
        case .facts(let new):
            out += updateFacts(new)
        case .connectRequested:
            connectPending = true
            cancelledBeforeBegin = false
        case .beginConnect(let opts):
            let skip = cancelledBeforeBegin
            connectPending = false
            cancelledBeforeBegin = false
            if skip { // a cancel came in while the refresh before the begin ran
                if !connect.isActive { connect = .cancelled }
            } else {
                out += begin(opts)
            }
        case .cancelConnect:
            if connectPending { cancelledBeforeBegin = true }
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
            // The request that is out may start late, after the start timer gave up: take it.
            if helperAlive, connect == .startingHelper || connect == .failed(.helperNotStarted) {
                helperStartedSeen = true
                connect = .waitingHelper
                out.append(.watchAttach(seconds: Self.helperSeconds))
            } else if helperAlive {
                helperStartedSeen = true
            }
        case .helperReply(let success, let message):
            helperAlive = false
            if !success { out += helperFailure(message, mayRetry: true) }
        case .helperFailed(let message):
            helperAlive = false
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
            // A dismiss does not cancel pairing or the check: work in progress stays, a finished failure of the last visit goes.
            if case .failed = pairing { pairing = .idle }
            if case .failed = check { check = .idle }
            if !connectPending {
                switch connect {
                case .failed, .cancelled: connect = .idle
                default: break
                }
            }
            tries = 0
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
            out += quiesceCheck()
            pairing = .idle
            facts.distrusted = false
            facts.hasPairing = true
            facts.checked = false
            check = .idle
            out += [.persistChecked(false), .persistDistrusted(false)]
            out += autoAdvance()
        case .pairingFailed(let kind):
            if pairing == .working { pairing = .failed(kind) }
        case .pairAgain:
            out += quiesceCheck()
            if connect.isActive { out += [.stopWatch, .cancelTimer(.retry), .cancelTimer(.vpnReturn)] }
            facts.distrusted = true
            pairing = .idle
            facts.checked = false
            check = .idle
            if connect != .ready { connect = .idle }
            out += [.persistChecked(false), .persistDistrusted(true)]
        case .runCheck(let connectVPN):
            out += runCheck(connectVPN: connectVPN)
        case .prepareDone(let outcome):
            out += prepareDone(outcome)
        case .resetSupport:
            if !connect.isActive, check != .resetting {
                out += quiesceCheck()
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
        guard !connect.isActive else { return [] }
        options = opts
        // A check and a connect do not run together: the connect waits and goes on when the check ends (see `handle`).
        if checkBusy {
            connect = .checking
            deferredConnect = true
            return []
        }
        return startFlow()
    }

    private mutating func startFlow() -> [ReadinessEffect] {
        attempt = 1
        attachSent = false
        vpnLeft = false
        debuggerClaimTried = false
        if facts.launchReady {
            if facts.regionHeld {
                connect = .ready
                return []
            }
            // CS_DEBUGGED alone (before iOS 26): the region is still to claim, and the debugger to let go.
            debuggerClaimTried = true
            claimReason = .afterAttach
            connect = .claimingRegion
            return [.claimRegion]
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
            return beginPrepare()
        }
        if helperAlive, (options.method ?? facts.method) == .builtIn {
            // The first request is still out: join it, never a second helper.
            attachSent = true
            if helperStartedSeen {
                connect = .waitingHelper
                return [.watchAttach(seconds: Self.helperSeconds)]
            }
            connect = .startingHelper
            return []
        }
        connect = .startingHelper
        attachSent = true
        helperAlive = true
        helperStartedSeen = false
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
        deferredConnect = false
        connect = .cancelled
        // A late attach still reaches `debuggerSeen` and makes the launch ready; a claim in flight cannot be stopped.
        debuggerClaimTried = wasClaiming
        return [.stopWatch, .pollVPN(false), .cancelTimer(.vpnReturn), .cancelTimer(.retry)]
    }

    private mutating func retry() -> [ReadinessEffect] {
        switch connect {
        case .failed, .cancelled:
            guard !checkBusy else { return [] }
            let out = startFlow()
            // A tap that sent nothing (it joined a request that is out) is not a try.
            if out.contains(where: { $0.sendsRequest }) { tries += 1 }
            return out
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
            return [.pollVPN(false), .cancelTimer(.vpnConnect)] + beginPrepare()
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
                    return beginPrepare()
                }
                connect = .startingHelper
                attachSent = true
                helperAlive = true
                helperStartedSeen = false
                return [.enableHelper(attempt: attempt)]
            }
        case .checkRetry:
            if case .retrying = check {
                check = .preparing
                return beginPrepare()
            }
        case .helperStart:
            // The request may still be out: `helperAlive` stays, so Try Again joins it.
            if connect == .startingHelper { return fail(.helperNotStarted) }
        case .prepareStall:
            // The request stays out: Try Again joins it, and its late answer still counts.
            if connect == .preparing { return fail(.prepareTimeout) }
            if check == .preparing { check = .failed(.prepareTimeout) }
        case .prepareNotice:
            if connect == .preparing || check == .preparing { prepareSlow = true }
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
            guard !debuggerClaimTried, !facts.regionHeld else { return [] }
            debuggerClaimTried = true
            claimReason = .signal
            return [.claimRegion]
        case .claimingRegion, .ready:
            return []
        }
    }

    private mutating func attachTimeout() -> [ReadinessEffect] {
        switch connect {
        case .waitingHelper:
            helperAlive = false
            return fail(.helperTimeout)
        case .waitingExternal(let kind): return fail(.externalTimeout(kind))
        default: return []
        }
    }

    private mutating func regionResult(held: Bool, failure: String?) -> [ReadinessEffect] {
        if held {
            facts.launchReady = true
            facts.regionHeld = true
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
        // `held` already counts a device that runs code without the region, so this is a real refusal.
        return fail(.regionNotHeld(failure))
    }

    // MARK: Setup

    private mutating func updateFacts(_ new: ReadinessFacts) -> [ReadinessEffect] {
        let wasLive = facts.launchReady
        var merged = new
        // The machine owns what its own events set until the disk and the process say the same.
        merged.launchReady = new.launchReady || wasLive
        merged.regionHeld = new.regionHeld || facts.regionHeld
        merged.distrusted = new.distrusted || facts.distrusted   // only a saved pairing clears it
        facts = merged
        var out: [ReadinessEffect] = []
        // After the app left for LocalDevVPN, the return (`appActive`) goes on; a helper started from the background would fail.
        if case .connectingVPN = connect, facts.vpnConnected, !vpnLeft {
            out += [.pollVPN(checkConnecting), .cancelTimer(.vpnReturn)] + attach()
        }
        if case .connecting = check, facts.vpnConnected, !vpnLeft {
            check = .preparing
            retryTarget = .check
            out += [.pollVPN(false), .cancelTimer(.vpnConnect)] + beginPrepare()
        }
        if facts.launchReady, !facts.regionHeld, connect.isActive {
            out += debuggerSeen()   // a debugger seen by any path leads to one claim
        } else if facts.regionHeld, connect.isActive, connect != .claimingRegion {
            connect = .ready
            out += [.stopWatch, .cancelTimer(.retry), .cancelTimer(.vpnReturn)]
        }
        return out + autoAdvance()
    }

    private mutating func runCheck(connectVPN: Bool) -> [ReadinessEffect] {
        guard facts.hasPairing, !pairingDistrusted, !connect.isActive else { return [] }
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
        return beginPrepare()
    }

    /// Sends the check, unless one is out already: then the state waits for that one's answer.
    private mutating func beginPrepare() -> [ReadinessEffect] {
        if prepareOut { return [] }
        prepareOut = true
        prepareStale = false
        return [.prepare]
    }

    private mutating func prepareDone(_ outcome: PrepareOutcome) -> [ReadinessEffect] {
        guard prepareOut else { return [] }
        prepareOut = false
        if prepareStale {
            // The answer is for an older pairing: drop it, and ask again if a state waits for a check.
            prepareStale = false
            return connect == .preparing || check == .preparing ? beginPrepare() : []
        }
        let forConnect = connect == .preparing
        let forCheck = check == .preparing
        let lateConnect = connect == .failed(.prepareTimeout)
        let lateCheck = check == .failed(.prepareTimeout)
        switch outcome {
        case .passed:
            facts.checked = true
            var out: [ReadinessEffect] = [.persistChecked(true)]
            if forCheck || lateCheck { check = .idle }
            if forConnect || lateConnect { out += attach() }
            return out + autoAdvance()
        case .failed(let message):
            guard forConnect || forCheck || lateConnect || lateCheck else { return [] }
            let failure = ConnectFailure.classify(helperMessage: message, situation: facts.network)
            if lateConnect || lateCheck {
                // A late failure is the answer of the request the timeout stopped waiting for.
                if lateCheck { check = .failed(failure) }
                if lateConnect { connect = .failed(failure); lastAttachFailed = failure.isAttachFailure }
                return []
            }
            let try_ = forConnect ? attempt : checkRetryAttempt
            if !(forConnect && forCheck), let problem = JITConnectionProblem(helperMessage: message),
               case .retry(let wait) = JITRetryPolicy.decision(situation: facts.network, problem: problem, attempt: try_) {
                if forConnect {
                    connect = .retrying(next: attempt + 1)
                    retryTarget = .prepare
                } else {
                    check = .retrying(next: checkRetryAttempt + 1)
                    checkRetryAttempt += 1
                    return [.startTimer(.checkRetry, seconds: wait)]
                }
                return [.startTimer(.retry, seconds: wait)]
            }
            if forCheck { check = .failed(failure) }
            if forConnect { return fail(failure) }
            return []
        }
    }

    /// Leaving the check for another state: its poll, timers and late answer go with it.
    private mutating func quiesceCheck() -> [ReadinessEffect] {
        var out: [ReadinessEffect] = []
        switch check {
        case .connecting: out += [.pollVPN(false), .cancelTimer(.vpnConnect)]
        case .retrying: out.append(.cancelTimer(.checkRetry))
        default: break
        }
        if check != .idle { check = .idle }
        if prepareOut { prepareStale = true }
        return out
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
