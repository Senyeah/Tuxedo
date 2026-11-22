// SPDX-License-Identifier: GPL-2.0-or-later
import Combine
import Foundation
import Network
import SwiftUI

/// Runs the readiness machine and publishes it; everything that blocks runs on the serial queue `work`.
@MainActor
final class Readiness: ObservableObject {
    static let shared = Readiness()

    /// `tux.jit.checked`: the setup check passed for the pairing file on disk.
    static let checkedKey = "tux.jit.checked"
    /// `tux.jit.distrusted`: Pair Again was chosen; cleared when a new pairing is saved.
    static let distrustedKey = "tux.jit.distrusted"

    @Published private(set) var machine = ReadinessMachine()
    /// A connect is about to begin (the facts are being read off the main thread).
    @Published private(set) var starting = false
    /// When the current wait for the debugger began; for "{s} s of 90".
    @Published private(set) var waitStartedAt: Date?
    @Published private(set) var txmPresent: Bool?
    /// The last message of the helper for a check or a reset, and whether it was good.
    @Published private(set) var helperNote: (text: String, ok: Bool)?
    /// SpringBoard's answer, read once off the main thread (`JITBootstrap.isTrollStoreInstalled` would block here).
    @Published private(set) var trollStoreProbe = false
    @Published private(set) var jailbroken = false

    var facts: ReadinessFacts { machine.facts }
    /// This launch has JIT. Views read this, never `JITBootstrap.ready`.
    var isLive: Bool { machine.facts.launchReady }
    var trollStoreInstalled: Bool { JITBootstrap.isInstalledWithTrollStore || trollStoreProbe }
    /// What a screen shows before the first connect: Ready, NeedsSetup or Unknown. Reads only.
    var silentCheck: SilentCheck { machine.facts.silentCheck }

    private let work = DispatchQueue(label: "nz.jackgreenhill.tuxedo.readiness", qos: .userInitiated)
    private let pathMonitor = NWPathMonitor()
    private var timers: [ReadinessTimer: Task<Void, Never>] = [:]
    private var watch: Task<Void, Never>?
    private var poll: Task<Void, Never>?
    private var launchWatch: Task<Void, Never>?
    private var vpnPolling = false
    private var setupPolling = false
    private var started = false
    /// Bumped by a stored pairing, so a refresh that read the disk before it does not write the old answer back.
    private var pairingEpoch = 0
    private var installedRead = false
    private var stikDebugInstalled = false
    private var pairingBag = Set<AnyCancellable>()

    private init() {
        pathMonitor.start(queue: DispatchQueue(label: "nz.jackgreenhill.tuxedo.readiness-path", qos: .utility))
    }

    /// The network path right now. The helper reaches this device through LocalDevVPN, but iOS may send that
    /// connection over cellular instead; knowing which network is in use decides the advice and the retries.
    var networkSituation: NetworkSituation {
        let path = pathMonitor.currentPath
        return NetworkSituation(NetworkPathSnapshot(
            isSatisfied: path.status == .satisfied,
            usesWiFi: path.usesInterfaceType(.wifi),
            usesCellular: path.usesInterfaceType(.cellular),
            usesWired: path.usesInterfaceType(.wiredEthernet)))
    }

    // MARK: Screen API

    /// Once, early (TuxApp.init). Reads the facts and keeps watching for a debugger until the launch has JIT.
    func start() {
        guard !started else { return }
        started = true
        OnDevicePairing.shared.$phase.sink { [weak self] phase in
            MainActor.assumeIsolated {
                switch phase {
                case .waiting, .pin: self?.send(.pairingStarted)
                case .failed(let message): self?.send(.pairingFailed(PairingFailure.classify(message)))
                case .idle: self?.send(.pairingStopped)
                case .paired: break   // the pairing file store reports it (pairingStored)
                }
            }
        }.store(in: &pairingBag)
        launchWatch = Task { [weak self] in await self?.watchLaunch() }
    }

    /// Start (the cover), the Home row and Settings. A second call while one runs does nothing.
    func connect(_ options: ConnectOptions = ConnectOptions()) {
        guard !starting, !machine.busy else { return }
        starting = true
        send(.connectRequested)
        Task {
            await refresh(includeVPN: true)
            starting = false
            send(.beginConnect(options))
        }
    }

    func cancelConnect() { send(.cancelConnect) }
    func retryConnect() { Task { await refresh(includeVPN: true); send(.retryConnect) } }
    func runCheck(connectVPN: Bool) { send(.runCheck(connectVPN: connectVPN)) }
    func startPairing() { send(.startPairing) }
    func cancelPairing() { send(.cancelPairing) }
    func pairAgain() {
        pairingEpoch += 1   // a refresh that read the disk before must not write the old flag back
        send(.pairAgain)
    }
    func resetSupport() { send(.resetSupport) }
    func setupOpened() { send(.setupOpened); Task { await refresh(includeVPN: true) } }
    func setupClosed() { send(.setupClosed) }

    /// From the scene phase: leaving for LocalDevVPN and coming back.
    func scenePhase(_ phase: ScenePhase) {
        switch phase {
        case .background: send(.appLeft)
        case .active:
            send(.appActive)
            Task { await refresh(includeVPN: vpnPolling || setupPolling) }
        default: break
        }
    }

    /// A pairing file was stored (on this device or imported).
    func pairingStored() {
        pairingEpoch += 1
        send(.pairingFinished)
    }

    // MARK: Events

    func send(_ event: ReadinessEvent) {
        var next = machine
        let effects = next.handle(event)
        if next != machine { machine = next }
        for effect in effects { perform(effect) }
    }

    // MARK: Facts

    private struct Sampled: Sendable {
        var hasPairing: Bool
        var vpnConnected: Bool?
        var ready: Bool
        var held: Bool
        var trollStore: Bool
        var jailbroken: Bool
    }

    /// Reads every fact. The blocking reads run on `work`.
    func refresh(includeVPN: Bool) async {
        let epoch = pairingEpoch
        let sampled: Sampled = await offMain {
            Sampled(hasPairing: JITPairingFileStore.exists,
                    vpnConnected: includeVPN ? LocalDevVPN.isConnected(log: false) : nil,
                    ready: JITBootstrap.ready,
                    held: JITBootstrap.prewarmed || JITBootstrap.isLive,
                    trollStore: JITBootstrap.isTrollStoreInstalled,
                    jailbroken: JITBootstrap.isJailbroken)
        }
        if trollStoreProbe != sampled.trollStore { trollStoreProbe = sampled.trollStore }
        if jailbroken != sampled.jailbroken { jailbroken = sampled.jailbroken }
        var f = machine.facts
        if epoch == pairingEpoch {
            f.hasPairing = sampled.hasPairing
            f.checked = sampled.hasPairing && UserDefaults.standard.bool(forKey: Self.checkedKey)
            f.distrusted = sampled.hasPairing && UserDefaults.standard.bool(forKey: Self.distrustedKey)
        }
        f.regionHeld = f.regionHeld || sampled.held
        if let connected = sampled.vpnConnected { f.vpnConnected = connected }
        // canOpenURL logs when a scheme is not declared, so it is asked at connect and poll time, not every second.
        if includeVPN || !installedRead {
            f.vpnInstalled = LocalDevVPN.isInstalled
            stikDebugInstalled = JITBootstrap.isStikDebugInstalled
            installedRead = true
        }
        f.launchReady = f.launchReady || sampled.ready
        f.canGrantOwnJIT = JITBootstrap.canGrantOwnJIT
        f.helperUnavailable = TuxBuiltInJIT.unavailableReason
        f.network = networkSituation
        let chosen = JITCoordinator.shared.method
        f.method = JITCoordinator.resolve(method: chosen, trollStore: trollStoreInstalled, jailbroken: jailbroken,
                                          paired: f.hasPairing, helperAvailable: f.helperUnavailable == nil,
                                          stikDebug: stikDebugInstalled).connectMethod
        send(.facts(f))
    }

    /// Looks for a debugger until the launch has JIT, so a late attach, from any helper, is always claimed.
    private func watchLaunch() async {
        await refresh(includeVPN: false)
        if machine.facts.canGrantOwnJIT || JITBootstrap.debuggedAtLaunch { send(.launchClaim) }
        while !Task.isCancelled, !machine.facts.regionHeld {
            try? await Task.sleep(nanoseconds: 1_000_000_000)
            await refresh(includeVPN: false)
            if await offMain({ JITBootstrap.debuggedFlag }) { send(.debuggerSeen) }
        }
    }

    // MARK: Effects

    private func perform(_ effect: ReadinessEffect) {
        switch effect {
        case .startPairing: OnDevicePairing.shared.start()
        case .cancelPairing: OnDevicePairing.shared.cancel()
        case .openLocalDevVPN: LocalDevVPN.open()
        case .pollVPN(let on): vpnPolling = on; updatePolling()
        case .pollSetupFacts(let on): setupPolling = on; updatePolling()
        case .startTimer(let timer, let seconds):
            timers[timer]?.cancel()
            timers[timer] = Task { [weak self] in
                try? await Task.sleep(nanoseconds: UInt64(seconds * 1_000_000_000))
                guard !Task.isCancelled else { return }
                self?.send(.timerFired(timer))
            }
        case .cancelTimer(let timer):
            timers[timer]?.cancel()
            timers[timer] = nil
        case .prepare: runPrepare()
        case .enableHelper(let attempt): runEnable(attempt: attempt)
        case .requestExternal(let kind): requestExternal(kind)
        case .watchAttach(let seconds): watchAttach(seconds: seconds)
        case .stopWatch:
            watch?.cancel()
            watch = nil
            waitStartedAt = nil
        case .claimRegion: runClaim()
        case .persistChecked(let value): UserDefaults.standard.set(value, forKey: Self.checkedKey)
        case .persistDistrusted(let value): UserDefaults.standard.set(value, forKey: Self.distrustedKey)
        case .resetSupportFiles: runReset()
        }
    }

    /// Facts that change without an event: LocalDevVPN installed (every 2 s) and connected (every second).
    private func updatePolling() {
        guard vpnPolling || setupPolling else {
            poll?.cancel()
            poll = nil
            return
        }
        guard poll == nil else { return }
        poll = Task { [weak self] in
            var tick = 0
            while !Task.isCancelled {
                guard let self else { return }
                if tick % 2 == 0 || self.vpnPolling { await self.refresh(includeVPN: true) }
                tick += 1
                try? await Task.sleep(nanoseconds: 1_000_000_000)
            }
        }
    }

    private func watchAttach(seconds: Double) {
        watch?.cancel()
        let deadline = Date().addingTimeInterval(seconds)
        waitStartedAt = Date()
        watch = Task { [weak self] in
            while !Task.isCancelled {
                guard let self else { return }
                if await self.offMain({ JITBootstrap.debuggedFlag }) {
                    if !Task.isCancelled { self.send(.debuggerSeen) }
                    return
                }
                if Date() >= deadline {
                    if !Task.isCancelled { self.send(.attachTimeout) }
                    return
                }
                try? await Task.sleep(nanoseconds: 500_000_000)
            }
        }
    }

    private func runClaim() {
        Task { [weak self] in
            guard let self else { return }
            let held = await offMain { JITBootstrap.claimRegion() }
            send(.regionResult(held: held, failure: JITBootstrap.lastFailure))
            objectWillChange.send()   // lastFailure is read by views and changes with no machine change
        }
    }

    private func runPrepare() {
        Task { [weak self] in
            guard let self else { return }
            if let reason = TuxBuiltInJIT.unavailableReason { send(.prepareDone(.failed(reason))); return }
            guard let pairing = await offMain({ try? JITPairingFileStore.data() }) else {
                send(.prepareDone(.failed("Pair this device or import its pairing file first.")))
                return
            }
            let port: UInt16? = await withCheckedContinuation { c in RemotePairingPortDiscovery.resolve { c.resume(returning: $0) } }
            TuxBuiltInJIT.send(.prepare(pairingData: pairing, rsdPort: port)) { [weak self] result in
                guard let self else { return }
                switch result {
                case .success(let response):
                    TuxLog.log("jit", "setup check \(response.success ? "passed" : "failed"): \(response.message)")
                    txmPresent = response.txmPresent
                    helperNote = (response.message, response.success)
                    send(.prepareDone(response.success ? .passed : .failed(response.message)))
                case .failure(let failure):
                    helperNote = nil
                    send(.prepareDone(.failed(failure.localizedDescription)))
                }
            }
        }
    }

    private func runEnable(attempt: Int) {
        Task { [weak self] in
            guard let self else { return }
            let (pairing, script) = await offMain { (try? JITPairingFileStore.data(), JITBootstrap.scriptBase64) }
            // A cancel during the read: nothing is sent.
            guard machine.connect == .startingHelper else { return }
            guard let pairing else { send(.attachRefused(.noPairing)); return }
            guard let script else { send(.attachRefused(.scriptMissing)); return }
            JITBootstrap.helperMayBeAttached = true
            TuxLog.log("jit", "enabling JIT with the built-in helper" + (attempt > 1 ? " (attempt \(attempt))" : ""))
            // No lookup first: it took 3 s to fail on an iPhone, and the helper finds the port itself when none is given.
            TuxBuiltInJIT.send(
                .enable(targetPID: getpid(), pairingData: pairing, scriptBase64: script, rsdPort: RemotePairingPortDiscovery.known),
                started: { [weak self] in self?.send(.helperStarted) },
                completion: { [weak self] result in
                    guard let self else { return }
                    switch result {
                    case .success(let response):
                        txmPresent = response.txmPresent
                        TuxLog.log("jit", "helper: \(response.message)")
                        send(.helperReply(success: response.success, message: response.message))
                    case .failure(let failure):
                        send(.helperFailed(failure.localizedDescription))
                    }
                })
        }
    }

    private func requestExternal(_ kind: ExternalHelper) {
        switch kind {
        case .stikDebug:
            // open() cannot say whether StikDebug exists; the 60 s wait for CS_DEBUGGED ends in a clear failure.
            if JITBootstrap.requestAttach() { send(.externalRequested(.stikDebug)) }
            else if JITBootstrap.requestTrollStoreAttach(installed: trollStoreInstalled) { send(.externalRequested(.trollStore)) }
            else { send(.externalMissing(.stikDebug)) }
        case .trollStore:
            if JITBootstrap.requestTrollStoreAttach(installed: trollStoreInstalled) { send(.externalRequested(.trollStore)) }
            else { send(.externalMissing(.trollStore)) }
        }
    }

    private func runReset() {
        helperNote = nil
        TuxBuiltInJIT.send(.resetDDI) { [weak self] result in
            guard let self else { return }
            switch result {
            case .success(let response):
                helperNote = (response.message, response.success)
                send(.resetDone(success: response.success))
            case .failure(let failure):
                helperNote = (failure.localizedDescription, false)
                send(.resetDone(success: false))
            }
        }
    }

    // MARK: Worker

    /// Runs a blocking read or claim on the worker queue.
    func offMain<T>(_ body: @escaping () -> T) async -> T {
        await withCheckedContinuation { continuation in
            work.async { continuation.resume(returning: body()) }
        }
    }
}

extension JITMethod {
    var connectMethod: ConnectMethod {
        switch self {
        case .stikDebug: return .stikDebug
        case .trollStore: return .trollStore
        case .jailbreak: return .jailbreak
        case .builtIn, .automatic: return .builtIn
        }
    }
}
