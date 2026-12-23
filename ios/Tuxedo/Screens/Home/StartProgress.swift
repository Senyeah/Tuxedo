// SPDX-License-Identifier: GPL-2.0-or-later
import Foundation

/// The start screen's state, from the tap on Start until Linux draws. Pure: readiness and session events in.
struct StartProgress: Equatable {
    enum Stage: String, CaseIterable { case shutDown, vpn, allow, boot }
    enum Status: Equatable { case waiting, running, done, failed }
    enum OtherApp: Equatable {
        case localDevVPN, stikDebug, trollStore
        var name: String {
            switch self {
            case .localDevVPN: return "LocalDevVPN"
            case .stikDebug: return "StikDebug"
            case .trollStore: return "TrollStore"
            }
        }
    }

    struct Row: Equatable {
        var stage: Stage
        var status = Status.waiting
        var began: TimeInterval?
        /// Only a stage that had work has a time.
        var took: TimeInterval?
        var worked = false
    }

    enum Failure: Equatable {
        case connect(ConnectFailure)
        /// LocalDevVPN did not come back: the connect still waits for it.
        case vpnStalled
        case boot(String)
    }

    enum CancelWay: Equatable {
        case wait          // a queued start or a connect
        case leaveSession  // nothing booted yet
        case forceStop     // Linux runs: ask first
    }

    private(set) var rows: [Row] = []
    private(set) var failure: Failure?
    private(set) var finished = false
    private(set) var ended = false
    private var session: SessionPhase?
    var opens: OtherApp?

    init(waitsForOther: Bool, vpn: Bool, opens: OtherApp? = nil, now: TimeInterval) {
        let stages: [Stage] = (waitsForOther ? [.shutDown] : []) + (vpn ? [.vpn] : []) + [.allow, .boot]
        rows = stages.map { Row(stage: $0) }
        self.opens = opens
        if waitsForOther { run(.shutDown, now) } else { run(stages[0], now) }
    }

    var over: Bool { finished || ended }
    func row(_ stage: Stage) -> Row? { rows.first { $0.stage == stage } }
    var waitingForOther: Bool { row(.shutDown).map { $0.status != .done } ?? false }
    private var booting: Bool { row(.boot)?.status != .waiting }

    var cancelWay: CancelWay {
        guard booting else { return .wait }
        return session?.engineLive == true ? .forceStop : .leaveSession
    }

    /// The times a start that reached the picture adds to "Usually".
    var durations: [Stage: TimeInterval] {
        guard finished else { return [:] }
        return Dictionary(uniqueKeysWithValues: rows.compactMap { r in r.stage == .shutDown ? nil : r.took.map { (r.stage, $0) } })
    }

    // MARK: Events

    mutating func otherStopped(now: TimeInterval) {
        guard !over, waitingForOther else { return }
        finish(.shutDown, now)
        run(rows[1].stage, now)
    }

    mutating func connect(_ phase: ConnectPhase, now: TimeInterval) {
        guard !over, !waitingForOther, !booting else { return }
        switch phase {
        case .idle, .checking:
            break
        case .connectingVPN(let stalled):
            guard row(.vpn) != nil else { return }
            back(.allow)
            run(.vpn, now)
            update(.vpn) { $0.worked = true; if stalled { $0.status = .failed } }
            failure = stalled ? .vpnStalled : nil
        case .preparing, .startingHelper, .waitingHelper, .waitingExternal, .retrying, .claimingRegion:
            failure = nil
            finish(.vpn, now)
            run(.allow, now)
            update(.allow) { $0.worked = true }
        case .ready:
            live(now: now)
        case .cancelled:
            ended = true
        case .failed(let why):
            let stage: Stage = (why == .vpnMissing || why == .vpnNotConnected) && row(.vpn) != nil ? .vpn : .allow
            if stage == .allow, row(.vpn)?.status == .running { back(.vpn) } // never tried: no tick for it
            update(stage) { $0.status = .failed }
            failure = .connect(why)
        }
    }

    /// Linux is allowed: the session boots.
    mutating func live(now: TimeInterval) {
        guard !over, !booting else { return }
        finish(.shutDown, now)
        finish(.vpn, now)
        finish(.allow, now)
        failure = nil
        run(.boot, now)
    }

    /// The session of this machine; nil when there is none.
    mutating func session(_ phase: SessionPhase?, drew: Bool, error: String?, now: TimeInterval) {
        guard !over, booting else { return }
        guard let phase, phase != .off else {
            if session != nil { ended = true }
            return
        }
        session = phase
        switch phase {
        case .failed:
            failure = .boot(error ?? "")
            update(.boot) { $0.status = .failed }
        case .stopped, .shuttingDown, .forceStopped:
            ended = true // the session screen or the list says it
        default:
            if row(.boot)?.status == .failed { // Try Again
                back(.boot)
                failure = nil
            }
            run(.boot, now)
            update(.boot) { $0.worked = true }
            if drew && phase.engineLive {
                finish(.boot, now)
                finished = true
            }
        }
    }

    // MARK: Rows

    private mutating func update(_ stage: Stage, _ change: (inout Row) -> Void) {
        guard let i = rows.firstIndex(where: { $0.stage == stage }) else { return }
        change(&rows[i])
    }

    private mutating func run(_ stage: Stage, _ now: TimeInterval) {
        update(stage) { r in
            guard r.status != .running else { return }
            r.status = .running
            r.began = r.began ?? now
            r.took = nil
        }
    }

    private mutating func finish(_ stage: Stage, _ now: TimeInterval) {
        update(stage) { r in
            guard r.status != .done else { return }
            r.status = .done
            r.took = r.worked || r.stage == .shutDown ? r.began.map { now - $0 } : nil
        }
    }

    private mutating func back(_ stage: Stage) {
        update(stage) { $0 = Row(stage: stage) }
    }

    // MARK: Words

    func title(_ stage: Stage, system: String, other: String) -> String {
        switch stage {
        case .shutDown: return "Shut down \(other)"
        case .vpn: return "Connect LocalDevVPN"
        case .allow: return "Allow Linux"
        case .boot: return "Start \(system)"
        }
    }

    /// The line under the running stage.
    func note(_ row: Row, usual: TimeInterval?, device: String) -> String? {
        if row.status == .failed { return failure.map { Self.reason($0, device: device) } }
        guard row.status == .running else { return nil }
        if let opens, row.stage == (opens == .localDevVPN ? .vpn : .allow) { return "Opens \(opens.name), then comes back" }
        return usual.map { "Usually \(max(Int($0.rounded()), 1)) s on this \(device)" }
    }

    static func reason(_ failure: Failure, device: String) -> String {
        switch failure {
        case .vpnStalled: return "It did not connect in \(Int(ReadinessMachine.vpnReturnSeconds)) s. Another VPN can block it."
        case .boot(let why): return why.isEmpty ? "The machine did not start." : why
        case .connect(let why):
            switch why {
            case .noPairing: return "This \(device) is not paired."
            case .vpnMissing: return "LocalDevVPN is not installed."
            case .vpnNotConnected: return "It is not connected. Another VPN can block it."
            case .helperTimeout: return "The helper did not attach in \(Int(ReadinessMachine.helperSeconds)) s."
            case .helperNotStarted: return "The helper did not start. Close Tuxedo and open it again."
            case .prepareTimeout: return "The setup check took too long."
            case .unreachable: return "This \(device) could not be reached over LocalDevVPN."
            case .cellularOnly: return "iOS used cellular. Turn Cellular Data off and on, then try again."
            case .pairingRefused: return "This \(device) no longer accepts the pairing."
            case .helperUnavailable(let why): return why
            case .scriptMissing: return "A file is missing. Install Tuxedo again."
            case .externalTimeout(.stikDebug): return "StikDebug did not attach in \(Int(ReadinessMachine.externalSeconds)) s."
            case .externalTimeout(.trollStore): return "TrollStore did not answer. Turn on URL Scheme in its Settings."
            case .externalMissing(.stikDebug): return "StikDebug is not installed."
            case .externalMissing(.trollStore): return "TrollStore could not be opened."
            case .jailbreakNotAllowed: return "Turn on Allow JIT in Apps in Dopamine, then open Tuxedo again."
            case .regionNotHeld(let why): return why ?? "iOS did not give Linux its memory."
            case .other(let message): return String(message.prefix(200))
            }
        }
    }

    /// The main button of a failure, then the others. `builtIn`: LocalDevVPN is part of this start.
    static func actions(_ failure: Failure, builtIn: Bool) -> [ConnectAction] {
        switch failure {
        case .boot: return [.tryAgain, .cancelStart]
        case .vpnStalled: return [.openLocalDevVPN, .tryAgain, .cancelStart]
        case .connect(let why):
            let offered = why.actions
            let main: ConnectAction
            if let special = offered.first(where: { [.setUp, .pairAgain, .getLocalDevVPN].contains($0) }) { main = special }
            else if builtIn, offered.contains(.openLocalDevVPN), why != .helperNotStarted { main = .openLocalDevVPN }
            else { main = .tryAgain }
            return main == .tryAgain ? [.tryAgain, .cancelStart] : [main, .tryAgain, .cancelStart]
        }
    }
}

/// The time of each stage of the last real starts, for "Usually 9 s".
struct StartDurations: Equatable {
    static let key = "tux.start.durations"
    static let kept = 5
    private(set) var stages: [String: [Double]] = [:]

    mutating func add(_ times: [StartProgress.Stage: TimeInterval]) {
        for (stage, seconds) in times where seconds > 0 {
            stages[stage.rawValue] = Array(((stages[stage.rawValue] ?? []) + [seconds]).suffix(Self.kept))
        }
    }

    /// The median; nil until there are two.
    func usual(_ stage: StartProgress.Stage) -> TimeInterval? {
        guard let all = stages[stage.rawValue]?.sorted(), all.count >= 2 else { return nil }
        let mid = all.count / 2
        return all.count % 2 == 1 ? all[mid] : (all[mid - 1] + all[mid]) / 2
    }

    static func load(_ d: UserDefaults = .standard) -> StartDurations {
        StartDurations(stages: d.dictionary(forKey: key) as? [String: [Double]] ?? [:])
    }

    func save(_ d: UserDefaults = .standard) { d.set(stages, forKey: Self.key) }
}
