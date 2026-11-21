// SPDX-License-Identifier: GPL-2.0-or-later
import SwiftUI
import UIKit

/// Drives the three screens: pairing, waiting, and the picture. Main thread only.
/// Link callbacks come on other queues and hop to the main queue in order (a Task would not keep the order of video frames).
@MainActor
final class ScreenModel: ObservableObject {
    enum Screen: Equatable { case pairing, waiting, picture }

    enum PairingStage: Equatable {
        case list
        case connecting(phone: String)
        case code(String, phone: String)
        case failed(String)
    }

    @Published private(set) var screen: Screen
    @Published private(set) var phones: [LinkEndpoint] = []
    @Published private(set) var pairingStage: PairingStage = .list
    @Published private(set) var peers: [LinkPeer]
    @Published private(set) var phoneState: LinkState = .running
    @Published private(set) var videoSize = CGSize.zero
    /// False after "Disconnect": the app waits for the owner to tap Connect.
    @Published private(set) var autoConnect = true
    @Published private(set) var showsDisconnect = false

    let video = VideoOutput()
    let audio = AudioOutput()
    private(set) var input: InputHub!

    private let store: LinkKeyStoring
    private let browser = LinkBrowser()
    private var browsing = false
    private var active = false
    private var lastResults: [LinkEndpoint] = []
    private var connection: LinkConnection?
    private var generation = 0
    private var retry: Task<Void, Never>?
    private var hideDisconnect: Task<Void, Never>?
    private var metricsTask: Task<Void, Never>?
    private var points = CGSize(width: 1024, height: 768)
    private var scale: CGFloat = 2
    private var sentSize: (UInt32, UInt32)?
    private var pairing: PairingSession?
    private var pairingKey: Data?
    private var pairingPhone: LinkEndpoint?
    private(set) weak var scene: UIWindowScene?

    init(store: LinkKeyStoring = KeychainLinkKeyStore()) {
        self.store = store
        let known = store.peers()
        peers = known
        screen = known.isEmpty ? .pairing : .waiting
        input = InputHub { [weak self] m in self?.send(m) }
        video.onNeedKeyframe = { [weak self] in self?.send(.needKeyframe) }
        browser.onResults = { [weak self] results in
            DispatchQueue.main.async { MainActor.assumeIsolated { self?.found(results) } }
        }
        browser.onFailed = { [weak self] why in
            NSLog("screen browse: %@", why)
            DispatchQueue.main.async { MainActor.assumeIsolated { self?.browseFailed() } }
        }
    }

    func use(scene: UIWindowScene?) {
        self.scene = scene
        input.use(scene: scene)
    }

    // MARK: foreground

    func setActive(_ on: Bool) {
        guard active != on else { return }
        active = on
        if on {
            startBrowsing()
        } else {
            stopBrowsing()
            retry?.cancel()
            input.releaseAll()
            dropConnection()
            cancelPairing()
            if screen == .picture { screen = .waiting }
            applyScreen()
        }
    }

    // MARK: browsing

    private func startBrowsing() {
        guard active, !browsing, screen != .picture else { return }
        browsing = true
        lastResults = []
        browser.start()
    }

    private func stopBrowsing() {
        guard browsing else { return }
        browsing = false
        browser.stop()
        lastResults = []
        phones = []
    }

    private func browseFailed() {
        // The browser died (for example, no local network access). Start it again after a pause.
        guard browsing else { return }
        browsing = false
        browser.stop()
        retry?.cancel()
        retry = Task { [weak self] in
            try? await Task.sleep(nanoseconds: 1_000_000_000)
            guard !Task.isCancelled else { return }
            self?.startBrowsing()
        }
    }

    private func found(_ results: [LinkEndpoint]) {
        guard browsing else { return }
        lastResults = results
        phones = results.filter { $0.mode == .pair }.sorted { $0.name < $1.name }
        tryConnect()
    }

    // MARK: connecting

    private func tryConnect() {
        guard active, autoConnect, screen == .waiting, connection == nil else { return }
        // Each paired iPad has its own phone listener, marked with `for`. An old phone without it is not matched.
        let me = store.localDeviceID()
        guard let phone = lastResults.first(where: { $0.mode == .link && $0.forScreenID == me && store.key(peerID: $0.deviceID) != nil }),
              let key = store.key(peerID: phone.deviceID) else { return }
        generation += 1
        let gen = generation
        let c = browser.connect(to: phone, psk: key, identity: store.localDeviceID())
        connection = c
        c.onState = { [weak self] s in
            DispatchQueue.main.async { MainActor.assumeIsolated { self?.connectionState(s, gen) } }
        }
        c.onMessage = { [weak self] m in
            DispatchQueue.main.async { MainActor.assumeIsolated { self?.received(m, gen) } }
        }
        c.start()
    }

    private func connectionState(_ s: LinkConnectionState, _ gen: Int) {
        guard gen == generation else { return }
        switch s {
        case .connecting: break
        case .ready: sendHello()
        case .closed:
            dropConnection()
            if screen == .picture { screen = .waiting }
            applyScreen()
            startBrowsing()
            scheduleRetry()
        }
    }

    /// Back off 1 s, then look at the phones in range again.
    private func scheduleRetry() {
        retry?.cancel()
        retry = Task { [weak self] in
            try? await Task.sleep(nanoseconds: 1_000_000_000)
            guard !Task.isCancelled else { return }
            self?.tryConnect()
        }
    }

    private func dropConnection() {
        generation += 1
        connection?.close()
        connection = nil
        sentSize = nil
        metricsTask?.cancel()
        input.detach()
        audio.stop()
        video.clear()
        videoSize = .zero
        phoneState = .running
    }

    private func received(_ m: LinkMessage, _ gen: Int) {
        guard gen == generation else { return }
        switch m {
        case let .videoFormat(width, height, sets):
            guard video.setFormat(parameterSets: sets) else { return }
            videoSize = CGSize(width: Int(width), height: Int(height))
            if screen != .picture {
                screen = .picture
                stopBrowsing()
                applyScreen()
            }
        case let .videoFrame(pts, key, data):
            video.enqueue(ptsNanos: pts, keyframe: key, data: data)
        case let .audioFormat(rate, channels):
            audio.start(rate: Int(rate), channels: Int(channels))
        case let .audio(data):
            audio.push(data)
        case let .state(s):
            phoneState = s
            if s == .stopped { endLink(retry: true) }
        default:
            break
        }
    }

    func send(_ m: LinkMessage) { connection?.send(m) }

    /// The phone's machine stopped, or the owner chose Disconnect.
    private func endLink(retry again: Bool) {
        dropConnection()
        screen = .waiting
        applyScreen()
        startBrowsing()
        if again { scheduleRetry() }
    }

    // MARK: size

    /// The window's size in points and the screen's scale. Sends hello again when the pixel size changes.
    func updateMetrics(points: CGSize, scale: CGFloat) {
        guard points.width > 0, points.height > 0 else { return }
        self.points = points
        self.scale = scale
        guard connection != nil, let sent = sentSize else { return }
        let now = ScreenMetrics.pixels(points: points, scale: scale)
        guard now != sent else { return }
        metricsTask?.cancel()
        metricsTask = Task { [weak self] in
            try? await Task.sleep(nanoseconds: 250_000_000) // a rotation sends several sizes
            guard !Task.isCancelled else { return }
            self?.sendHello()
        }
    }

    private func sendHello() {
        guard let connection else { return }
        let px = ScreenMetrics.pixels(points: points, scale: scale)
        sentSize = px
        connection.send(.hello(version: LinkMessage.protocolVersion, width: px.width, height: px.height, scale: Float(scale), hevc: true))
    }

    // MARK: owner's actions

    /// The hidden exit: a four-finger tap.
    func revealDisconnect() {
        showsDisconnect = true
        hideDisconnect?.cancel()
        hideDisconnect = Task { [weak self] in
            try? await Task.sleep(nanoseconds: 4_000_000_000)
            guard !Task.isCancelled else { return }
            self?.showsDisconnect = false
        }
    }

    func disconnect() {
        hideDisconnect?.cancel()
        showsDisconnect = false
        autoConnect = false
        endLink(retry: false)
    }

    func connectNow() {
        autoConnect = true
        startBrowsing()
        tryConnect()
    }

    func forget(_ peer: LinkPeer) {
        store.forget(peerID: peer.id)
        peers = store.peers()
        if peers.isEmpty {
            dropConnection()
            autoConnect = true
            screen = .pairing
            applyScreen()
            startBrowsing()
        } else if connection != nil {
            endLink(retry: false)
        }
    }

    // MARK: pairing

    func beginPairing() {
        dropConnection()
        retry?.cancel()
        pairingStage = .list
        screen = .pairing
        applyScreen()
        startBrowsing()
    }

    /// Back from the pairing screen to waiting. Only when a phone is paired.
    func leavePairing() {
        guard !peers.isEmpty else { return }
        cancelPairing()
        screen = .waiting
        autoConnect = true
        applyScreen()
        tryConnect()
    }

    func pair(with phone: LinkEndpoint) {
        guard pairingStage == .list || isFailed else { return }
        cancelPairing()
        pairingPhone = phone
        pairingStage = .connecting(phone: phone.name)
        let session = PairingSession(endpoint: phone.endpoint, deviceID: store.localDeviceID(), name: UIDevice.current.name)
        session.onCode = { [weak self, weak session] code, key in
            guard let self, self.pairing === session else { return }
            self.pairingKey = key
            self.pairingStage = .code(code, phone: phone.name)
        }
        session.onVerdict = { [weak self, weak session] verdict in
            guard let self, self.pairing === session else { return }
            self.pairingEnded(verdict)
        }
        session.onFailed = { [weak self, weak session] why in
            guard let self, self.pairing === session else { return }
            NSLog("screen pairing: %@", why)
            self.pairing = nil
            self.pairingKey = nil
            self.pairingStage = .failed("Pairing stopped. Check that both devices have Wi-Fi on, then try again.")
        }
        pairing = session
        session.start()
    }

    private var isFailed: Bool {
        if case .failed = pairingStage { return true }
        return false
    }

    func retryPairing() {
        cancelPairing()
    }

    /// The key is stored only after the phone says "accepted".
    private func pairingEnded(_ verdict: PairingVerdict) {
        let phone = pairingPhone, key = pairingKey
        pairing = nil
        pairingKey = nil
        pairingPhone = nil
        switch verdict {
        case .accepted:
            guard let phone, let key else {
                pairingStage = .failed("Pairing stopped. Try again.")
                return
            }
            store.save(key: key, peerID: phone.deviceID, peerName: phone.name)
            peers = store.peers()
            pairingStage = .list
            screen = .waiting
            autoConnect = true
            applyScreen()
            tryConnect()
        case .rejected:
            pairingStage = .failed("The iPhone did not accept the code. Try again.")
        }
    }

    private func cancelPairing() {
        pairing?.cancel()
        pairing = nil
        pairingKey = nil
        pairingPhone = nil
        pairingStage = .list
    }

    // MARK: screen

    private func applyScreen() {
        UIApplication.shared.isIdleTimerDisabled = screen == .picture
        if screen == .picture { input.attach() } else { input.detach() }
        NotificationCenter.default.post(name: .tuxScreenChanged, object: nil)
    }
}

extension Notification.Name {
    /// The host view controller asks UIKit again for the pointer lock and the home indicator.
    static let tuxScreenChanged = Notification.Name("tux.screen.changed")
}
