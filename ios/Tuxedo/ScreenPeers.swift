// SPDX-License-Identifier: GPL-2.0-or-later
import Foundation
import Network
#if canImport(UIKit)
import UIKit
#endif

/// The phone's side of one pairing run, as a pure state machine with no network.
/// The screen sends the key exchange and then its identity (kind 5). The owner decides only after both.
struct PhonePairingFlow {
    struct Shown: Equatable {
        let code: String
        let screen: PairingIdentity
    }

    struct Step: Equatable {
        var send: [Data] = []
        /// Both the code and the identity are known: show them.
        var shown: Shown?
        var failed: String?
    }

    struct Decision: Equatable {
        var send: Data
        /// Set only when the owner accepted: store this key under the screen's device ID.
        var save: (key: Data, peerID: String, peerName: String)?

        static func == (a: Decision, b: Decision) -> Bool {
            a.send == b.send && a.save?.key == b.save?.key && a.save?.peerID == b.save?.peerID && a.save?.peerName == b.save?.peerName
        }
    }

    private var machine = PairingMachine(role: .phone)
    private var stream = PairingPhoneStream()
    private var code: String?
    private var key: Data?
    private var identity: PairingIdentity?
    private(set) var shown: Shown?
    private(set) var decided = false
    private(set) var failed = false

    mutating func start() -> Step {
        Step(send: machine.start().send)
    }

    mutating func receive(_ bytes: Data) -> Step {
        guard !failed, !decided else { return Step() }
        var step = Step()
        let out = stream.feed(bytes)
        if !out.machine.isEmpty {
            let r = machine.receive(out.machine)
            step.send = r.send
            if let e = r.error { return fail("pairing error: \(e)") }
            if let c = r.code, let k = r.key, code == nil { code = c; key = k }
        }
        if out.malformed { return fail("bad identity from the screen") }
        if let id = out.identity { identity = PairingIdentity(deviceID: id.deviceID, name: Self.cleanName(id.name)) }
        if shown == nil, let code, let identity {
            shown = Shown(code: code, screen: identity)
            step.shown = shown
        }
        return step
    }

    /// nil before the code and the identity are both there, or after a decision or a failure.
    mutating func decide(accept: Bool) -> Decision? {
        guard let shown, !decided, !failed, let key else { return nil }
        decided = true
        let verdict = PairingVerdictFrame.frame(accept ? .accepted : .rejected)
        return Decision(send: verdict, save: accept ? (key, shown.screen.deviceID, shown.screen.name) : nil)
    }

    private mutating func fail(_ why: String) -> Step {
        failed = true
        return Step(failed: why)
    }

    static func cleanName(_ s: String) -> String {
        let t = s.trimmingCharacters(in: .whitespacesAndNewlines)
        return t.isEmpty ? "iPad" : t
    }
}

/// One pairing run on a connection that the pairing listener accepted. Callbacks run on the main queue.
final class PhonePairingSession {
    var onShown: ((PhonePairingFlow.Shown) -> Void)?
    var onSaved: ((PairingIdentity) -> Void)?
    var onEnded: ((_ failure: String?) -> Void)?

    private let queue = DispatchQueue(label: "tuxedo.phone.pairing")
    private let connection: NWConnection
    private let save: (Data, String, String) -> Void
    private var flow = PhonePairingFlow()
    private var ended = false
    private var registryID: Int?

    init(connection: NWConnection, save: @escaping (Data, String, String) -> Void) {
        self.connection = connection
        self.save = save
        registryID = LinkNetRegistry.shared.track(.connection, p2p: connection.parameters.includePeerToPeer)
    }

    func start() {
        connection.stateUpdateHandler = { [weak self] s in self?.queue.async { self?.handle(s) } }
        connection.start(queue: queue)
    }

    /// The owner pressed Pair or Cancel.
    func decide(accept: Bool) {
        queue.async { [self] in
            guard !ended, let d = flow.decide(accept: accept) else { return }
            if let s = d.save {
                save(s.key, s.peerID, s.peerName)
                let id = PairingIdentity(deviceID: s.peerID, name: s.peerName)
                DispatchQueue.main.async { self.onSaved?(id) }
            }
            connection.send(content: d.send, completion: .contentProcessed { [weak self] _ in
                self?.queue.async { self?.finish(nil) }
            })
        }
    }

    func cancel() {
        queue.async { [self] in finish(nil) }
    }

    private func handle(_ s: NWConnection.State) {
        guard !ended else { return }
        switch s {
        case .ready:
            send(flow.start().send)
            receive()
        case let .failed(e): finish("\(e)")
        case let .waiting(e): finish("\(e)")
        case .cancelled: finish(nil)
        default: break
        }
    }

    private func receive() {
        connection.receive(minimumIncompleteLength: 1, maximumLength: 4096) { [weak self] data, _, complete, error in
            guard let self, !self.ended else { return }
            if let data, !data.isEmpty { self.feed(data) }
            if self.ended { return }
            if let error { self.finish("\(error)"); return }
            if complete {
                if !self.flow.decided { self.finish("The screen closed the connection.") }
                return
            }
            self.receive()
        }
    }

    private func feed(_ data: Data) {
        let step = flow.receive(data)
        send(step.send)
        if let why = step.failed { finish(why); return }
        if let shown = step.shown { DispatchQueue.main.async { self.onShown?(shown) } }
    }

    private func send(_ frames: [Data]) {
        for f in frames {
            connection.send(content: f, completion: .contentProcessed { [weak self] error in
                if let error { self?.queue.async { self?.finish("\(error)") } }
            })
        }
    }

    private func finish(_ failure: String?) {
        guard !ended else { return }
        ended = true
        connection.stateUpdateHandler = nil
        connection.cancel()
        LinkNetRegistry.shared.release(registryID)
        DispatchQueue.main.async { self.onEnded?(failure) }
    }
}

/// The paired iPads, and pairing a new one. Shared by Settings and every session's ScreenLink. Main thread only.
@MainActor
final class ScreenPeers: ObservableObject {
    enum Pairing: Equatable {
        case idle
        /// Listening in pair mode: the iPad must open Tuxedo Screen and choose this iPhone.
        case waiting
        case code(String, screen: String)
        case failed(String)
    }

    @Published private(set) var peers: [LinkPeer]
    @Published private(set) var pairing = Pairing.idle

    let store: LinkKeyStoring
    let deviceName: String
    /// False in tests: no Bonjour, a port to dial.
    let advertise: Bool
    private(set) var pairingPort: NWEndpoint.Port?
    private var listeners: [LinkNet: LinkListener] = [:]
    private var discovery = LinkDiscoveryPolicy()
    private var session: PhonePairingSession?
    private let wifi: LinkWiFiMonitor
    private var wifiObserver: Int?
    private var defaultsObserver: NSObjectProtocol?

    init(store: LinkKeyStoring, deviceName: String, advertise: Bool = true, wifi: LinkWiFiMonitor = .shared) {
        self.wifi = wifi
        self.store = store
        self.deviceName = deviceName
        self.advertise = advertise
        peers = store.peers()
    }

    #if canImport(UIKit)
    static let shared = ScreenPeers(store: KeychainLinkKeyStore(), deviceName: UIDevice.current.name)
    #endif

    var localDeviceID: String { store.localDeviceID() }

    func key(for peerID: String) -> Data? { store.key(peerID: peerID) }

    /// Reads the store again, after something else changed it.
    func reload() { peers = store.peers() }

    func forget(_ peer: LinkPeer) {
        store.forget(peerID: peer.id)
        peers = store.peers()
    }

    // MARK: pairing

    func startPairing() {
        cancelPairing()
        discovery = LinkDiscoveryPolicy()
        discovery.begin(hasInfraWiFi: wifi.current?.has)
        guard startPairListener(.infra) else {
            pairing = .failed("The iPhone could not start listening. Check that Local Network access is on.")
            discovery.end()
            return
        }
        pairing = .waiting
        // Peer-to-peer (AWDL) only with no infrastructure Wi-Fi, or the Direct link switch. It follows changes while we wait.
        reconcilePairListeners()
        wifiObserver = wifi.observe { [weak self] r in
            MainActor.assumeIsolated {
                LinkLog.log("net pairing infraWiFi=\(r.has) (\(r.text))")
                self?.discovery.wifi(r.has)
                self?.reconcilePairListeners()
            }
        }
        defaultsObserver = NotificationCenter.default.addObserver(forName: UserDefaults.didChangeNotification, object: nil, queue: .main) { [weak self] _ in
            MainActor.assumeIsolated {
                guard let self, self.discovery.mode != LinkP2PMode.current else { return }
                self.discovery.setMode(LinkP2PMode.current)
                self.reconcilePairListeners()
            }
        }
    }

    private func reconcilePairListeners() {
        guard pairing == .waiting, session == nil else { return }
        let nets = discovery.listeners(linkUp: false)
        if nets.contains(.p2p) {
            if listeners[.p2p] == nil, startPairListener(.p2p) { LinkLog.log("net p2p pairing listener started: \(discovery.p2pReason)") }
        } else if let l = listeners[.p2p] {
            l.stop()
            listeners[.p2p] = nil
        }
    }

    @discardableResult
    private func startPairListener(_ net: LinkNet) -> Bool {
        guard listeners[net] == nil else { return true }
        let l = LinkListener(deviceID: localDeviceID, name: deviceName, mode: .pair, psk: nil, identity: nil, peerToPeer: net == .p2p)
        l.onRawConnection = { [weak self] c in
            DispatchQueue.main.async { MainActor.assumeIsolated { self?.accept(c) } }
        }
        l.onReady = { [weak self] port in
            DispatchQueue.main.async { MainActor.assumeIsolated { if net == .infra || self?.pairingPort == nil { self?.pairingPort = port } } }
        }
        l.onFailed = { [weak self] why in
            NSLog("screen pairing listener: %@", why)
            DispatchQueue.main.async {
                MainActor.assumeIsolated { self?.fail("The iPhone could not start listening. Check that Local Network access is on.") }
            }
        }
        do {
            try l.start(advertise: advertise)
        } catch {
            return false
        }
        listeners[net] = l
        return true
    }

    private func stopPairListeners() {
        if let wifiObserver { wifi.remove(wifiObserver) }
        wifiObserver = nil
        if let defaultsObserver { NotificationCenter.default.removeObserver(defaultsObserver) }
        defaultsObserver = nil
        for l in listeners.values { l.stop() }
        listeners = [:]
        discovery.end()
        pairingPort = nil
    }

    /// A link started. A pairing listener that waits stops, since it keeps AWDL on. A run that shows a code goes on.
    func linkStarted() {
        guard pairing == .waiting else { return }
        fail("Pairing stopped because an iPad linked. Start it again when the link ends.")
    }

    /// Back to idle: the listener and any run stop.
    func cancelPairing() {
        if case .code = pairing {
            session?.decide(accept: false) // the screen waits for a verdict; the session ends itself after sending it
        } else {
            session?.cancel()
        }
        session = nil
        stopPairListeners()
        pairing = .idle
    }

    func decide(accept: Bool) {
        guard case .code = pairing else { return }
        session?.decide(accept: accept)
    }

    private func accept(_ c: NWConnection) {
        guard pairing == .waiting, session == nil else { c.cancel(); return } // one screen at a time
        let s = PhonePairingSession(connection: c) { [weak self] key, id, name in
            // Runs on the session's queue. The store has its own lock.
            self?.store.save(key: key, peerID: id, peerName: name)
        }
        s.onShown = { [weak self, weak s] shown in
            guard let self, self.session === s else { return }
            self.pairing = .code(shown.code, screen: shown.screen.name)
        }
        s.onSaved = { [weak self, weak s] _ in
            guard let self, self.session === s else { return }
            self.peers = self.store.peers()
        }
        s.onEnded = { [weak self, weak s] failure in
            guard let self, self.session === s else { return }
            self.session = nil
            self.stopPairListeners()
            if let failure {
                NSLog("screen pairing: %@", failure)
                self.pairing = .failed("Pairing stopped. Check that both devices have Wi-Fi on, then try again.")
            } else {
                self.pairing = .idle
            }
        }
        session = s
        stopPairListeners() // one run at a time: no listener, so no AWDL, during it
        s.start()
    }

    private func fail(_ why: String) {
        session?.cancel()
        session = nil
        stopPairListeners()
        pairing = .failed(why)
    }
}
