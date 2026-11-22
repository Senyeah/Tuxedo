// SPDX-License-Identifier: GPL-2.0-or-later
import Combine
import Foundation
import Network
import SwiftUI
import UIKit

/// How Tuxedo gets a debugger attached. See docs/06-built-in-jit.md.
enum JITMethod: String, CaseIterable, Identifiable {
    /// TrollStore or jailbreak first, then a paired built-in helper or StikDebug.
    case automatic
    case stikDebug
    case trollStore
    case jailbreak
    case builtIn

    var id: String { rawValue }
    var title: String {
        switch self {
        case .automatic: return "Automatic"
        case .stikDebug: return "StikDebug"
        case .trollStore: return "TrollStore"
        case .jailbreak: return "Jailbreak (Dopamine)"
        case .builtIn: return "Built-in StikJIT"
        }
    }
}

/// Where Built-in StikJIT's pairing file came from.
enum JITPairingSource: String {
    /// Made by Tuxedo on this device (iOS 27, OnDevicePairing).
    case onDevice
    /// Imported from a file made on a computer.
    case imported
}

/// The RPPairing file Built-in StikJIT authenticates with. Lives in Documents,
/// so it is visible through Finder file sharing -- it is device-sensitive and
/// is only ever sent to Tuxedo's own helper process.
enum JITPairingFileStore {
    static var directory: URL {
        FileManager.default.urls(for: .documentDirectory, in: .userDomainMask)[0]
            .appendingPathComponent("StikJIT", isDirectory: true)
    }
    static var url: URL { directory.appendingPathComponent("pairingFile.plist") }
    static var exists: Bool { FileManager.default.fileExists(atPath: url.path) }
    private static let sourceKey = "tux.jitPairingSource"

    static var source: JITPairingSource? {
        guard exists else { return nil }
        return UserDefaults.standard.string(forKey: sourceKey).flatMap(JITPairingSource.init(rawValue:)) ?? .imported
    }

    static func data() throws -> Data { try Data(contentsOf: url) }

    static func importFile(from source: URL) throws {
        let scoped = source.startAccessingSecurityScopedResource()
        defer { if scoped { source.stopAccessingSecurityScopedResource() } }
        try store(try Data(contentsOf: source), source: .imported)
    }

    /// Validates an RPPairing plist and makes it the pairing file.
    static func store(_ data: Data, source: JITPairingSource) throws {
        guard !data.isEmpty,
              let plist = try? PropertyListSerialization.propertyList(from: data, options: [], format: nil),
              let dictionary = plist as? [String: Any],
              let publicKey = dictionary["public_key"] as? Data, publicKey.count == 32,
              let privateKey = dictionary["private_key"] as? Data, privateKey.count == 32,
              let identifier = dictionary["identifier"] as? String, !identifier.isEmpty else {
            throw NSError(domain: "TuxJIT", code: 10,
                          userInfo: [NSLocalizedDescriptionKey:
                            "That is not a remote pairing file. Make one with the StikDebug pairing-file guide and try again."])
        }
        try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true)
        try data.write(to: url, options: .atomic)
        UserDefaults.standard.set(source.rawValue, forKey: sourceKey)
    }
}

/// The walkthrough's and Settings' view of the readiness model (Readiness.swift): it keeps their published values
/// and their texts, and starts every connect through the model. Nothing here blocks or polls.
@MainActor
final class JITCoordinator: ObservableObject {
    static let shared = JITCoordinator()

    @Published var method: JITMethod {
        didSet { UserDefaults.standard.set(method.rawValue, forKey: "tux.jitMethod") }
    }
    @Published var showSetup = false
    @Published private(set) var connectionProblem: JITConnectionProblem?
    /// What to tell the user, and which buttons to offer, for the last connection problem.
    @Published private(set) var advice: JITAdvice?
    @Published private(set) var busy = false
    @Published private(set) var status: String?
    @Published private(set) var error: String?
    @Published private(set) var txmPresent: Bool?
    /// The setup check passed for the current pairing file (saved: `tux.jit.checked`).
    @Published private(set) var prepared = false
    @Published private(set) var pairingSource = JITPairingFileStore.source
    /// Bumped each time the launch gets JIT, by the built-in helper or another way. Tuxedo stays in the foreground
    /// for that, so nothing else tells a view the region is held.
    @Published private(set) var attachGeneration = 0

    var hasPairing: Bool { pairingSource != nil }

    var networkSituation: NetworkSituation { Readiness.shared.networkSituation }

    private var mirrored = ReadinessMachine()
    private var bag = Set<AnyCancellable>()

    private init() {
        method = UserDefaults.standard.string(forKey: "tux.jitMethod")
            .flatMap(JITMethod.init(rawValue:)) ?? .automatic
        Readiness.shared.$machine.sink { [weak self] machine in
            MainActor.assumeIsolated { self?.mirror(machine) }
        }.store(in: &bag)
        Readiness.shared.$starting.sink { [weak self] starting in
            MainActor.assumeIsolated { self?.updateBusy(starting: starting) }
        }.store(in: &bag)
        Readiness.shared.$txmPresent.sink { [weak self] value in
            MainActor.assumeIsolated { self?.txmPresent = value }
        }.store(in: &bag)
    }

    /// The method that applies, from what is installed. Pure: the caller passes what it knows, so no view body
    /// reads SpringBoard (the TrollStore probe blocks).
    static func resolve(method: JITMethod, trollStore: Bool, jailbroken: Bool, paired: Bool,
                        helperAvailable: Bool, stikDebug: Bool) -> JITMethod {
        guard method == .automatic else { return method }
        if trollStore { return .trollStore }
        if jailbroken { return .jailbreak }
        if paired && helperAvailable { return .builtIn }
        if stikDebug { return .stikDebug }
        return .builtIn
    }

    var resolvedMethod: JITMethod {
        Self.resolve(method: method, trollStore: Readiness.shared.trollStoreInstalled, jailbroken: JITBootstrap.isJailbroken,
                     paired: hasPairing, helperAvailable: TuxBuiltInJIT.isAvailable, stikDebug: JITBootstrap.isStikDebugInstalled)
    }

    var automaticDescription: String {
        switch resolvedMethod {
        case .stikDebug: return "StikDebug is installed, so Tuxedo will open it."
        case .trollStore: return "TrollStore is installed, so Tuxedo will ask it to turn on Linux support."
        case .jailbreak: return "This device is jailbroken, so Linux support comes from the jailbreak's Allow JIT in Apps setting."
        default: return hasPairing
            ? "Tuxedo will use its paired built-in helper."
            : "StikDebug, TrollStore and a jailbreak were not found, so Tuxedo will use its built-in helper."
        }
    }

    func refreshPairingStatus() {
        pairingSource = JITPairingFileStore.source
    }

    private func log(_ line: String) { TuxLog.log("jit", line) }

    /// "Turn on JIT at launch": when Tuxedo opens without JIT, ask the built-in StikJIT for it straight away, once per launch.
    /// Only when StikJIT can do it unattended -- it is available here and already paired -- so opening Tuxedo never lands in
    /// the setup walkthrough by surprise.
    static let autoEnableKey = "tux.jit.autoEnable"
    private var autoTried = false

    /// A Tuxedo TrollStore installed asks TrollStore for JIT each time it opens without it (#135), unless turned off in Settings:
    /// TrollStore attaches to the running Tuxedo for a moment, with nothing to tap.
    static let trollStoreAutoKey = "tux.jit.trollStoreAuto"
    static var trollStoreAuto: Bool { UserDefaults.standard.object(forKey: trollStoreAutoKey) as? Bool ?? true }

    /// Starts JIT at launch when asked. The model opens LocalDevVPN to connect it and goes on at the return to the foreground.
    func enableAtLaunchIfAsked() {
        guard !autoTried else { return }
        if JITBootstrap.isInstalledWithTrollStore, Self.trollStoreAuto {
            autoTried = true
            guard !Readiness.shared.isLive else { return }
            log("installed by TrollStore: asking it for JIT at launch")
            method = .trollStore
            connect(.trollStore, connectVPN: false)
            return
        }
        guard UserDefaults.standard.bool(forKey: Self.autoEnableKey) else { return }
        autoTried = true
        guard !Readiness.shared.isLive else { return }
        guard TuxBuiltInJIT.isAvailable, hasPairing else {
            log("JIT at launch is on, but built-in StikJIT is not available or not paired; skipped")
            return
        }
        log("turning JIT on at launch with built-in StikJIT")
        method = .builtIn
        connect(.builtIn, connectVPN: true)
    }

    /// Get a debugger attached with whichever method applies, or open the setup
    /// walkthrough when that method is not set up yet.
    func enable() {
        guard !Readiness.shared.isLive else { return }
        // Turn On JIT while JIT is already being turned on (at launch, by itself) started a second helper, which attached
        // once the first let go and then stayed: with a debugger on, every trap stops Tuxedo until it answers, and the
        // phone ran process spawns 2x and a shell loop 1.5x slower (2026-11-09).
        guard !busy else {
            log("Turn On JIT: JIT is being turned on already; nothing more to do")
            return
        }
        switch resolvedMethod {
        case .automatic:
            assertionFailure("Automatic must resolve to a concrete JIT method")
        case .stikDebug:
            connect(.stikDebug, connectVPN: false)
        case .trollStore:
            connect(.trollStore, connectVPN: false)
        case .jailbreak:
            connect(.jailbreak, connectVPN: false)
        case .builtIn:
            guard TuxBuiltInJIT.isAvailable, hasPairing else {
                log("built-in JIT is not set up; opening the walkthrough")
                error = nil
                showSetup = true
                return
            }
            connect(.builtIn, connectVPN: false)
        }
    }

    private func connect(_ method: ConnectMethod, connectVPN: Bool) {
        error = nil
        connectionProblem = nil
        advice = nil
        Readiness.shared.connect(ConnectOptions(origin: .walkthrough, connectVPN: connectVPN, method: method))
    }

    func importPairingFile(_ source: URL) {
        do {
            try JITPairingFileStore.importFile(from: source)
            OnDevicePairing.shared.cancel()
            refreshPairingStatus()
            method = .builtIn
            Readiness.shared.pairingStored()
            status = "Pairing file imported."
            error = nil
            log("pairing file imported")
        } catch {
            self.error = error.localizedDescription
        }
    }

    /// OnDevicePairing finished: its file becomes the pairing file and Built-in StikJIT the method.
    func storeOnDevicePairing(_ data: Data) throws {
        try JITPairingFileStore.store(data, source: .onDevice)
        refreshPairingStatus()
        method = .builtIn
        Readiness.shared.pairingStored()
        status = "Paired on this device."
        error = nil
    }

    /// Check LocalDevVPN and the Developer Disk Image, mounting it when needed. The model retries on cellular; see JITRetryPolicy.
    func prepareBuiltIn() {
        guard checkBuiltInReady() else { return }
        error = nil
        connectionProblem = nil
        advice = nil
        Readiness.shared.runCheck(connectVPN: false)
    }

    func enableBuiltIn() {
        guard checkBuiltInReady() else { return }
        connect(.builtIn, connectVPN: false)   // a missing script is reported by the model, after its off-main read
    }

    func resetDDI() {
        error = nil
        Readiness.shared.resetSupport()
    }

    private func checkBuiltInReady() -> Bool {
        if let reason = TuxBuiltInJIT.unavailableReason {
            error = reason
            return false
        }
        guard hasPairing else {
            error = "Pair this device or import its pairing file first."
            return false
        }
        return true
    }

    // MARK: Mirror of the model

    /// Copies the model's state into the values the walkthrough reads, with the texts it always showed.
    private func mirror(_ m: ReadinessMachine) {
        let old = mirrored
        mirrored = m
        prepared = m.facts.checked
        updateBusy(starting: Readiness.shared.starting)
        guard m.connect != old.connect || m.check != old.check else { return }

        switch m.connect {
        case .idle, .cancelled:
            break
        case .checking, .connectingVPN, .startingHelper, .waitingHelper, .waitingExternal, .retrying, .preparing, .claimingRegion:
            if let text = connectStatus(m) { status = text }
            error = nil
            connectionProblem = nil
            advice = nil
        case .ready:
            if old.connect != .ready && old.connect != .idle {
                status = "Linux support is on."
                error = nil
                attachGeneration += 1
                log("JIT is on")
            }
        case .failed(let failure):
            guard old.connect != m.connect else { break }
            status = nil
            error = text(for: failure)
            log("JIT failed: \(error ?? "no text")")
            if m.options.origin == .walkthrough { showSetup = true }
        }

        switch m.check {
        case .preparing, .connecting:
            status = "Checking LocalDevVPN and the Developer Disk Image…"
            error = nil
            connectionProblem = nil
            advice = nil
        case .retrying(let next):
            status = JITRetryPolicy.statusText(nextAttempt: next)
        case .resetting:
            status = "Resetting the Developer Disk Image cache…"
            error = nil
        case .failed(let failure):
            status = nil
            error = text(for: failure)
        case .idle:
            if case .preparing = old.check, m.facts.checked {
                status = Readiness.shared.helperNote?.text
                error = nil
            } else if case .resetting = old.check {
                let note = Readiness.shared.helperNote
                status = note?.ok == true ? note?.text : nil
                error = note?.ok == false ? note?.text : nil
            }
        }
    }

    private func updateBusy(starting: Bool) {
        let now = starting || mirrored.connect.isActive || mirrored.checkBusy
        if busy != now { busy = now }
    }

    private func connectStatus(_ m: ReadinessMachine) -> String? {
        switch m.connect {
        case .preparing: return "Checking LocalDevVPN and the Developer Disk Image…"
        case .startingHelper: return "Starting Tuxedo's helper…"
        case .waitingHelper: return "Waiting for the helper to attach…"
        case .waitingExternal(.stikDebug): return "Waiting for StikDebug to attach…"
        case .waitingExternal(.trollStore): return "Waiting for TrollStore to turn on Linux support…"
        case .retrying(let next): return JITRetryPolicy.statusText(nextAttempt: next)
        default: return nil
        }
    }

    /// The failure as shown: a connection problem gets its plain explanation for the network in use (the helper's own
    /// message is already in the log).
    private func text(for failure: ConnectFailure) -> String? {
        switch failure {
        case .noPairing: return nil
        case .vpnMissing: return "LocalDevVPN is not installed; install it from the App Store and try again."
        case .vpnNotConnected: return "LocalDevVPN is not connected."
        case .helperTimeout:
            return "The helper did not attach within 90 seconds. Check that LocalDevVPN is connected, then try again."
        case .unreachable(let message), .cellularOnly(let message), .pairingRefused(let message):
            connectionProblem = JITConnectionProblem(helperMessage: message)
            advice = JITNetworkAdvice.advice(forHelperMessage: message, situation: networkSituation)
            return advice?.message ?? message
        case .helperUnavailable(let reason): return reason
        case .helperNotStarted: return "Tuxedo's helper did not start. Close Tuxedo and open it again."
        case .prepareTimeout: return "The setup check took too long. Connect LocalDevVPN and try again."
        case .scriptMissing: return "A file is missing from this installation. Reinstall Tuxedo."
        case .externalTimeout(.stikDebug): return "StikDebug did not attach within a minute. Make sure it's installed and try again."
        case .externalTimeout(.trollStore):
            return "TrollStore did not turn on Linux support. In TrollStore's Settings turn on URL Scheme, and make sure Tuxedo was "
                 + "installed through TrollStore (or is signed with get-task-allow)."
        case .externalMissing(.stikDebug): return "StikDebug is not installed. Install it, or use the built-in helper."
        case .externalMissing(.trollStore):
            return "TrollStore could not be opened. Install Tuxedo through TrollStore, or choose another method."
        case .jailbreakNotAllowed: return "Turn on Allow JIT in Apps in Dopamine's settings, then open Tuxedo again."
        case .regionNotHeld(let reason): return reason ?? JITBootstrap.lastFailure ?? "Tuxedo could not reserve memory for Linux."
        case .other(let message): return message
        }
    }
}

/// LocalDevVPN, which Built-in StikJIT and StikDebug reach the device through:
/// open it to connect when it is installed, otherwise its App Store page.
enum LocalDevVPN {
    static let appStore = URL(string: "https://apps.apple.com/us/app/localdevvpn/id6755608044")!
    /// `enable` connects the VPN; `scheme` has LocalDevVPN return to Tuxedo afterwards.
    static let connect = URL(string: "localdevvpn://enable?scheme=tux")!

    static var isInstalled: Bool { UIApplication.shared.canOpenURL(URL(string: "localdevvpn://")!) }

    /// Whether its tunnel is up: a tunnel interface that is up with an address in 10.7.0.0/16 (LocalDevVPN's own is
    /// 10.7.1.1), the network it routes to reach this device at 10.7.0.1, StikJIT's default device address.
    static var isConnected: Bool { isConnected(log: true) }

    /// Walks `getifaddrs`: off the main thread only (Readiness reads it on its worker queue).
    static func isConnected(log: Bool) -> Bool {
        assert(!Thread.isMainThread, "LocalDevVPN.isConnected walks the interface list; run it off the main thread")
        var list: UnsafeMutablePointer<ifaddrs>?
        guard getifaddrs(&list) == 0, let first = list else { return false }
        defer { freeifaddrs(list) }
        for p in sequence(first: first, next: { $0.pointee.ifa_next }) {
            let ifa = p.pointee
            guard (ifa.ifa_flags & UInt32(IFF_UP)) != 0, let sa = ifa.ifa_addr, sa.pointee.sa_family == UInt8(AF_INET) else { continue }
            let ip = sa.withMemoryRebound(to: sockaddr_in.self, capacity: 1) { UInt32(bigEndian: $0.pointee.sin_addr.s_addr) }
            if ip >> 16 == 0x0a07, String(cString: ifa.ifa_name).hasPrefix("utun") {
                if log { TuxLog.log("jit", "LocalDevVPN tunnel on \(String(cString: ifa.ifa_name))") }
                return true
            }
        }
        return false
    }
    static var actionTitle: String { isInstalled ? "Connect LocalDevVPN" : "Get LocalDevVPN" }

    @MainActor static func open() {
        let installed = isInstalled
        TuxLog.log("jit", "LocalDevVPN \(installed ? "connect" : "app-store")")
        UIApplication.shared.open(installed ? connect : appStore)
    }
}

/// The device advertises RemotePairing on a port it picks at boot, while
/// StikJIT defaults to the old fixed 49152. Find the advertised port so
/// Built-in StikJIT keeps working after the device restarts.
enum RemotePairingPortDiscovery {
    private static let serviceType = "_remotepairing._tcp"
    private static let queue = DispatchQueue(label: "nz.jackgreenhill.tuxedo.remotepairing-discovery", qos: .utility)
    private static let lock = NSLock()
    private static var cachedPort: UInt16?
    private static var lastFailure: Date?

    /// Calls back on the main thread. nil means the helper should use StikJIT's
    /// default.
    /// The port found earlier in this run, if any.
    static var known: UInt16? {
        lock.lock()
        defer { lock.unlock() }
        return cachedPort
    }

    static func resolve(timeout: TimeInterval = 3, completion: @escaping (UInt16?) -> Void) {
        lock.lock()
        if let cachedPort {
            lock.unlock()
            DispatchQueue.main.async { completion(cachedPort) }
            return
        }
        if let lastFailure, Date().timeIntervalSince(lastFailure) < 30 {
            lock.unlock()
            DispatchQueue.main.async { completion(nil) }
            return
        }
        lock.unlock()

        queue.async {
            let port = discover(timeout: timeout)
            lock.lock()
            if let port {
                cachedPort = port
                lastFailure = nil
            } else {
                lastFailure = Date()
            }
            lock.unlock()
            TuxLog.log("jit", "RemotePairing port "
                        + (port.map { String($0) } ?? "not found; using StikJIT's default"))
            DispatchQueue.main.async { completion(port) }
        }
    }

    /// Without peer-to-peer first, for half the budget: the service is on lo0 in the normal case, and
    /// peer-to-peer turns AWDL on. Then with it, for the rest, so the total stays `timeout`.
    private static func discover(timeout: TimeInterval) -> UInt16? {
        let first = timeout / 2
        if let port = browse(timeout: first, peerToPeer: false) {
            TuxLog.log("jit", "RemotePairing found without peer-to-peer")
            return port
        }
        TuxLog.log("jit", "RemotePairing not found in \(first) s without peer-to-peer; trying with it")
        let port = browse(timeout: timeout - first, peerToPeer: true)
        if port != nil { TuxLog.log("jit", "RemotePairing found with peer-to-peer") }
        return port
    }

    private static func browse(timeout: TimeInterval, peerToPeer: Bool) -> UInt16? {
        let parameters = NWParameters.tcp
        parameters.includePeerToPeer = peerToPeer
        let browser = NWBrowser(for: .bonjour(type: serviceType, domain: nil), using: parameters)
        if peerToPeer { LinkNetRegistry.shared.noteP2PObject() }

        let semaphore = DispatchSemaphore(value: 0)
        let resultLock = NSLock()
        var finished = false
        var resolvedPort: UInt16?
        var pendingConnection: NWConnection?

        func finish(_ port: UInt16?) {
            resultLock.lock()
            if !finished {
                finished = true
                resolvedPort = port
                semaphore.signal()
            }
            resultLock.unlock()
        }

        func hasFinished() -> Bool {
            resultLock.lock()
            defer { resultLock.unlock() }
            return finished
        }

        browser.browseResultsChangedHandler = { results, _ in
            guard !hasFinished() else { return }

            let preferred = results.first { result in
                result.interfaces.contains { $0.name == "lo0" }
            } ?? results.first
            guard let result = preferred, case .service = result.endpoint else { return }

            resultLock.lock()
            let alreadyConnecting = pendingConnection != nil
            if !alreadyConnecting {
                pendingConnection = NWConnection(to: result.endpoint, using: parameters)
                if peerToPeer { LinkNetRegistry.shared.noteP2PObject() }
            }
            let connection = pendingConnection
            resultLock.unlock()

            guard !alreadyConnecting, let connection else { return }

            connection.stateUpdateHandler = { state in
                switch state {
                case .ready:
                    if let remoteEndpoint = connection.currentPath?.remoteEndpoint,
                       case .hostPort(_, let port) = remoteEndpoint {
                        finish(port.rawValue)
                    } else {
                        finish(nil)
                    }
                case .failed, .cancelled:
                    finish(nil)
                default:
                    break
                }
            }
            connection.start(queue: queue)
        }

        browser.stateUpdateHandler = { state in
            switch state {
            case .failed, .cancelled:
                finish(nil)
            default:
                break
            }
        }

        browser.start(queue: queue)
        _ = semaphore.wait(timeout: .now() + timeout)
        browser.cancel()

        resultLock.lock()
        let connectionToCancel = pendingConnection
        resultLock.unlock()
        connectionToCancel?.cancel()

        resultLock.lock()
        defer { resultLock.unlock() }
        return resolvedPort
    }
}

