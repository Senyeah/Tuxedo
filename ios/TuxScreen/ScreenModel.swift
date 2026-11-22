// SPDX-License-Identifier: GPL-2.0-or-later
import SwiftUI
import UIKit

/// Drives the two screens: waiting and the picture. Main thread only.
/// Link callbacks come on other queues and hop to the main queue in order (a Task would not keep the order of video frames).
@MainActor
final class ScreenModel: ObservableObject {
    enum Screen: Equatable { case waiting, picture }

    @Published private(set) var screen: Screen
    /// iPhones with a fallback key.
    @Published private(set) var peers: [LinkPeer]
    /// The iPhones the system paired with this iPad.
    @Published private(set) var awareDevices: [AwareDevice] = []
    @Published private(set) var aware: AwareStatus
    @Published private(set) var phoneState: LinkState = .running
    @Published private(set) var videoSize = CGSize.zero
    /// False after "Disconnect": the app waits for the owner to tap Connect.
    @Published private(set) var autoConnect = true
    @Published private(set) var showsDisconnect = false
    /// The owner's picture quality in Mbit/s. The phone gets it after each hello and at each change.
    @Published private(set) var bitrateMbit = BitrateChoice.load()
    /// "Sharper colour": the owner wants 4:2:2. The phone gets it after each hello and at each change. The decoder turns it off if this iPad cannot decode it.
    @Published private(set) var chroma422 = ChromaChoice.load()
    /// The scene's window covers the whole screen. False when the owner shrank it.
    @Published private(set) var windowFillsScreen = true
    /// The system locked the orientation (only done for a centred, screen-sized scene). Needs `screen.lockOrientation`.
    @Published private(set) var orientationLocked = false
    /// The Waiting screen's hint about corner touches, until the owner dismisses it for good.
    @Published private(set) var showsCornerHint = !UserDefaults.standard.bool(forKey: CornerHint.dismissedKey)
    /// Margin around the picture, in points (see PictureInset).
    let edgeInset = PictureInset.load()

    let video = VideoOutput()
    let cursor = CursorOverlay()
    let audio = AudioOutput()
    private(set) var input: InputHub!

    private let store: LinkKeyStoring
    private let browser = LinkBrowser()
    private let awareBrowser = AwareBrowsing()
    private var transport = LinkTransportPolicy(role: .subscriber)
    private var stopDeviceWatch: (() -> Void)?
    private var graceTask: Task<Void, Never>?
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
    private(set) weak var scene: UIWindowScene?
    private var sent = SentCounts()
    private var statsTask: Task<Void, Never>?
    private var statsAt: TimeInterval = 0
    private var statsBytes: UInt64 = 0
    private var lastBrowse = ""
    private var cancelled = 0
    private var cancelledNearCorner = 0
    private let acks = AckCounter()

    /// A count that the decoder's queue and the main thread both touch.
    private final class AckCounter {
        private let lock = NSLock()
        private var n = 0
        func increment() { lock.lock(); n += 1; lock.unlock() }
        var value: Int { lock.lock(); defer { lock.unlock() }; return n }
    }

    /// Messages this side sent over the link, for the stats line.
    private struct SentCounts {
        var down = 0, move = 0, up = 0, touchFrame = 0, touchCancel = 0, mouse = 0, key = 0, needKey = 0, acks = 0, notSent = 0
        var touchLogged = 0, traceLogged = 0, mouseLogged = 0, keyLogged = 0
    }

    init(store: LinkKeyStoring = KeychainLinkKeyStore()) {
        self.store = store
        let known = store.peers()
        peers = known
        aware = LinkAware.status(.subscribe)
        screen = .waiting
        input = InputHub { [weak self] m in self?.send(m) }
        ScreenLog.log("config", "bitrate target \(bitrateMbit) Mbit/s (stored \(UserDefaults.standard.object(forKey: BitrateChoice.defaultsKey) == nil ? "none, default" : "yes")) edgeInset=\(edgeInset)pt transport=\(transport.override.rawValue) decode=\(video.usesDecoder ? "VTDecompressionSession" : "direct")")
        video.onChromaFailure = { [weak self] status in self?.chromaUndecodable(status: status) }
        video.onNeedKeyframe = { [weak self] why in
            ScreenLog.log("keyframe", "needKeyframe sent: \(why)")
            self?.send(.needKeyframe)
        }
        ScreenLog.log("boot", "screen=\(screen) peers=\(known.map { "\($0.name)/\($0.id.prefix(8))" }) device=\(store.localDeviceID().prefix(8))")
        ScreenLog.log("aware", "capability supported=\(aware.supported) (\(aware.reason))")
        browser.onResults = { [weak self] results in
            DispatchQueue.main.async { MainActor.assumeIsolated { self?.found(results) } }
        }
        browser.onFailed = { [weak self] why in
            NSLog("screen browse: %@", why)
            ScreenLog.log("browse", "FAILED transport=network error=\(why)")
            DispatchQueue.main.async { MainActor.assumeIsolated { self?.browseFailed() } }
        }
        awareBrowser.onEndpoint = { [weak self] e in
            DispatchQueue.main.async { MainActor.assumeIsolated { self?.connectAware(e, force: false) } }
        }
        awareBrowser.onEvent = { text in ScreenLog.log("aware", text) }
        awareBrowser.onFailed = { [weak self] why in
            ScreenLog.log("aware", "browser FAILED error=\(why)")
            DispatchQueue.main.async { MainActor.assumeIsolated { self?.awareBrowseFailed() } }
        }
        stopDeviceWatch = LinkAware.watchDevices(.subscribe, onChange: { [weak self] list in
            MainActor.assumeIsolated { self?.devicesChanged(list) }
        }, onError: { why in
            ScreenLog.log("aware", "paired devices FAILED error=\(why)")
        })
    }

    func dismissCornerHint() {
        UserDefaults.standard.set(true, forKey: CornerHint.dismissedKey)
        showsCornerHint = false
    }

    func use(scene: UIWindowScene?) {
        self.scene = scene
        input.use(scene: scene)
    }

    // MARK: foreground

    func setActive(_ on: Bool) {
        guard active != on else { return }
        active = on
        ScreenLog.log("app", "active=\(on) screen=\(screen)")
        if on {
            startBrowsing()
        } else {
            stopBrowsing()
            retry?.cancel()
            input.releaseAll()
            dropConnection()
            if screen == .picture { screen = .waiting }
            applyScreen()
        }
    }

    // MARK: browsing

    private func startBrowsing() {
        // No browser while a connection exists: the radio rests (Apple's advice for power).
        guard active, !browsing, screen != .picture, connection == nil else { return }
        transport.aware(supported: aware.supported, paired: awareDevices.count)
        transport.begin(now: LinkConnection.clock())
        ScreenLog.log("browse", "start \(transport.text)")
        browsing = true
        lastResults = []
        applyBrowsers()
        scheduleGrace()
    }

    /// Wi-Fi Aware browses when the policy says so. Bonjour browsing costs little and tells the policy whether a fallback exists.
    private func applyBrowsers() {
        if transport.wantsAware {
            if !awareBrowser.isRunning {
                ScreenLog.log("aware", "browser start")
                awareBrowser.start()
            }
        } else if awareBrowser.isRunning {
            ScreenLog.log("aware", "browser stop")
            awareBrowser.stop()
        }
        if transport.override != .aware { browser.start() } else { browser.stop() }
    }

    /// The end of the grace time lets the fallback in: ask the policy again then.
    private func scheduleGrace() {
        graceTask?.cancel()
        graceTask = nil
        guard browsing, let at = transport.nextCheck(now: LinkConnection.clock()) else { return }
        graceTask = Task { [weak self] in
            let wait = at - LinkConnection.clock()
            if wait > 0 { try? await Task.sleep(nanoseconds: UInt64(wait * 1e9) + 1_000_000) }
            guard !Task.isCancelled else { return }
            ScreenLog.log("transport", "Wi-Fi Aware made no link in \(Int(LinkTransportPolicy.awareGrace)) s: the network link may be used")
            self?.tryConnect()
        }
    }

    private func stopBrowsing() {
        guard browsing else { return }
        ScreenLog.log("browse", "stop")
        browsing = false
        graceTask?.cancel()
        graceTask = nil
        browser.stop()
        awareBrowser.stop()
        transport.stop()
        lastResults = []
    }

    private func browseFailed() {
        // The browser died (for example, no local network access). Start it again after a pause.
        guard browsing else { return }
        stopBrowsing()
        retry?.cancel()
        retry = Task { [weak self] in
            try? await Task.sleep(nanoseconds: 1_000_000_000)
            guard !Task.isCancelled else { return }
            self?.startBrowsing()
        }
    }

    private func awareBrowseFailed() {
        guard browsing else { return }
        awareBrowser.stop()
        ScreenLog.log("aware", "browser restart in 5 s")
        Task { [weak self] in
            try? await Task.sleep(nanoseconds: 5_000_000_000)
            guard let self, self.browsing else { return }
            self.applyBrowsers()
        }
    }

    private func devicesChanged(_ list: [AwareDevice]) {
        ScreenLog.log("aware", "paired devices count=\(list.count) \(list.map { "\($0.name ?? "unnamed")/\($0.id)" })")
        awareDevices = list
        // No pairing left: the fallback keys go too. The next Wi-Fi Aware link hands them over again.
        if list.isEmpty, !peers.isEmpty {
            ScreenLog.log("aware", "no paired device: fallback keys removed (\(peers.count))")
            for p in peers { store.forget(peerID: p.id) }
            peers = store.peers()
        }
        transport.aware(supported: aware.supported, paired: list.count)
        guard browsing else { return }
        applyBrowsers()
        scheduleGrace()
    }

    private func found(_ results: [LinkEndpoint]) {
        guard browsing else { return }
        let text = results.map { "\($0.name) id=\($0.deviceID.prefix(8)) for=\($0.forScreenID.prefix(8))" }.sorted()
        if text.joined() != lastBrowse {
            lastBrowse = text.joined()
            ScreenLog.log("browse", "results transport=network (\(results.count)): \(text.isEmpty ? "none" : text.joined(separator: "; "))")
        }
        lastResults = results
        tryConnect()
    }

    // MARK: connecting

    /// The fallback: a phone's Bonjour listener for this iPad, when the policy lets it in.
    private func tryConnect() {
        guard active, autoConnect, screen == .waiting, connection == nil, browsing else { return }
        // Each paired phone has its own listener, marked with `for`.
        let candidates = lastResults.filter { $0.forScreenID == store.localDeviceID() && store.key(peerID: $0.deviceID) != nil }
        guard transport.wantsNetwork(now: LinkConnection.clock(), endpointAvailable: !candidates.isEmpty),
              let phone = candidates.first, let key = store.key(peerID: phone.deviceID) else { return }
        ScreenLog.log("connect", "attempt phone=\(phone.name) id=\(phone.deviceID.prefix(8)) transport=network \(transport.text)")
        begin(LinkBrowser.connect(to: phone, psk: key, identity: store.localDeviceID()), phoneName: phone.name)
    }

    /// A paired phone publishes. `force`: the system picker just chose it, before the paired list shows it.
    private func connectAware(_ e: AwareEndpoint, force: Bool) {
        guard active, autoConnect, screen == .waiting, connection == nil, browsing, force || transport.wantsAware else { return }
        guard let c = e.connect() else {
            ScreenLog.log("connect", "aware endpoint could not connect")
            return
        }
        ScreenLog.log("connect", "attempt phone=\(e.name ?? "?") device=\(e.deviceID) transport=aware \(transport.text)")
        begin(c, phoneName: e.name ?? "iPhone")
    }

    /// Both links: from here the frames, the touch input and the stats are the same.
    private func begin(_ c: LinkConnection, phoneName: String) {
        generation += 1
        let gen = generation
        cursor.begin(gen)
        connection = c
        stopBrowsing()
        transport.connected(c.transport)
        let kind = c.transport.rawValue
        c.onPath = { info, initial in
            ScreenLog.log("path", "\(initial ? "at ready" : "changed") phone=\(phoneName) transport=\(kind) \(info.text)")
        }
        c.onMetrics = { text in ScreenLog.log("link", text) }
        // The phone counts frames in flight: every frame is answered, decoded or dropped. The decoder's queue answers.
        let counter = acks
        video.onHandled = { [weak c] pts in
            counter.increment()
            c?.send(.videoAck(ptsNanos: pts))
        }
        c.onState = { [weak self] s in
            DispatchQueue.main.async { MainActor.assumeIsolated { self?.connectionState(s, gen) } }
        }
        c.onMessage = { [weak self, cursor] m in
            if cursor.receive(m, generation: gen) { return } // straight to the cursor layer, not behind the video frames
            let arrived = LinkConnection.clock()
            DispatchQueue.main.async { MainActor.assumeIsolated { self?.received(m, gen, arrived: arrived) } }
        }
        c.start()
    }

    private func connectionState(_ s: LinkConnectionState, _ gen: Int) {
        guard gen == generation else { return }
        switch s {
        case .connecting: break
        case .ready:
            let kind = connection?.transport
            ScreenLog.log("connect", "link ready transport=\(kind?.rawValue ?? "?")")
            // First on a Wi-Fi Aware link: tell the phone who this iPad is. It answers with the key of the fallback link.
            if kind == .aware { connection?.send(.peerIdentity(deviceID: store.localDeviceID(), name: UIDevice.current.name)) }
            sendHello()
        case let .closed(reason):
            let kind = connection?.transport
            ScreenLog.log("connect", "closed reason=\(reason ?? "closed by this side") transport=\(kind?.rawValue ?? "?") screen=\(screen)")
            dropConnection()
            if screen == .picture { screen = .waiting }
            applyScreen()
            if kind == .aware {
                // The browser finds the phone at once: a pause stops a tight loop of failed connects.
                retry?.cancel()
                retry = Task { [weak self] in
                    try? await Task.sleep(nanoseconds: 1_000_000_000)
                    guard !Task.isCancelled else { return }
                    self?.startBrowsing()
                }
            } else {
                startBrowsing()
                scheduleRetry()
            }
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
        cursor.end()
        if connection != nil { ScreenLog.log("connect", "drop connection") }
        transport.ended(now: LinkConnection.clock())
        stopStats()
        connection?.close()
        connection = nil
        video.onHandled = nil
        sentSize = nil
        metricsTask?.cancel()
        input.detach()
        audio.stop()
        video.clear()
        videoSize = .zero
        phoneState = .running
    }

    private func received(_ m: LinkMessage, _ gen: Int, arrived: TimeInterval) {
        guard gen == generation else { return }
        switch m {
        case let .videoFormat(width, height, sets):
            ScreenLog.log("video", "videoFormat received \(width)x\(height) parameterSets=\(sets.count)")
            guard video.setFormat(parameterSets: sets) else { return }
            ScreenLog.log("video", "chroma wish=\(chroma422 ? "4:2:2" : "4:2:0") stream=\(video.facts.map { "\($0.chromaText) \($0.bitDepth) bit" } ?? "unknown")")
            videoSize = CGSize(width: Int(width), height: Int(height))
            if screen != .picture {
                screen = .picture
                stopBrowsing()
                applyScreen()
                startStats()
            }
        case let .videoFrame(pts, key, data):
            video.enqueue(ptsNanos: pts, keyframe: key, data: data, arrivedAt: arrived)
        case let .audioFormat(rate, channels):
            audio.start(rate: Int(rate), channels: Int(channels))
        case let .audio(data):
            audio.push(data, arrived: arrived)
        case .fallbackKey:
            // Only a Wi-Fi Aware link carries keys: the system encrypts it.
            guard connection?.transport == .aware, let peer = LinkKeyExchange.screenReceive(m, store: store) else { break }
            ScreenLog.log("connect", "fallback key stored for phone \(peer.name) id=\(peer.id.prefix(8)) received over aware")
            peers = store.peers()
        case let .state(s):
            ScreenLog.log("state", "received \(s) (was \(phoneState))")
            phoneState = s
            if s == .stopped { endLink(retry: true) }
        default:
            break
        }
    }

    func send(_ m: LinkMessage) {
        switch m {
        case let .touch(slot, phase, x, y):
            switch phase {
            case 0: sent.down += 1
            case 1: sent.move += 1
            default: sent.up += 1
            }
            if sent.touchLogged < 12 {
                sent.touchLogged += 1
                ScreenLog.log("touch", "send #\(sent.touchLogged) slot=\(slot) phase=\(phase) x=\(x) y=\(y) connected=\(connection != nil)")
            }
        case .touchFrame: sent.touchFrame += 1
        case .touchCancel: sent.touchCancel += 1
        case let .mouse(dx, dy, buttons, wheel, pan):
            sent.mouse += 1
            if sent.mouseLogged < 12 {
                sent.mouseLogged += 1
                ScreenLog.log("mouse", "send #\(sent.mouseLogged) dx=\(dx) dy=\(dy) buttons=\(buttons) wheel=\(wheel) pan=\(pan)")
            }
        case let .key(usage, down):
            sent.key += 1
            if sent.keyLogged < 12 {
                sent.keyLogged += 1
                ScreenLog.log("key", "send #\(sent.keyLogged) usage=\(usage) down=\(down)")
            }
        case .needKeyframe: sent.needKey += 1
        default: break
        }
        connection?.send(m)
    }

    /// A contact that reached the touch surface: sent, or not and why. The first 12 are logged, with every refusal counted.
    func touchTrace(_ t: TouchSurface.Trace) {
        switch t {
        case let .sent(raw, picture, slot, x, y):
            guard sent.traceLogged < 12 else { return }
            sent.traceLogged += 1
            ScreenLog.log("touch", "down #\(sent.traceLogged) raw=\(Self.text(raw)) picture=\(Self.text(picture)) startsInside=\(TouchMapping.startsInside(raw, picture)) slot=\(slot) sent x=\(x) y=\(y)")
        case let .notSent(reason, raw, picture):
            sent.notSent += 1
            guard sent.notSent <= 12 else { return }
            ScreenLog.log("touch", "NOT sent #\(sent.notSent) reason=\(reason) raw=\(raw.map(Self.text) ?? "-") picture=\(Self.text(picture)) startsInside=\(raw.map { TouchMapping.startsInside($0, picture) }.map(String.init) ?? "-")")
        }
    }

    /// A touch the system took from the touch surface. Logged with the point and whether it is near a corner.
    func touchCancelled(at p: CGPoint, in size: CGSize) {
        cancelled += 1
        let near = TouchCorner.isNear(p, in: size)
        if near { cancelledNearCorner += 1 }
        ScreenLog.log("touch", "CANCELLED #\(cancelled) at=\(Self.text(p)) surface=\(Self.text(CGPoint(x: size.width, y: size.height))) nearCorner=\(near)")
    }

    nonisolated static func text(_ p: CGPoint) -> String { String(format: "(%.1f,%.1f)", p.x, p.y) }
    nonisolated static func text(_ r: CGRect) -> String { String(format: "(%.1f,%.1f %.1fx%.1f)", r.minX, r.minY, r.width, r.height) }

    // MARK: stats

    private func startStats() {
        stopStats()
        statsAt = LinkConnection.clock()
        statsBytes = 0
        _ = video.takeStats()
        _ = connection?.statsSnapshot(resetWindow: true)
        statsTask = Task { [weak self] in
            while !Task.isCancelled {
                try? await Task.sleep(nanoseconds: 2_000_000_000)
                guard !Task.isCancelled else { return }
                self?.logStats()
            }
        }
    }

    private func stopStats() {
        statsTask?.cancel()
        statsTask = nil
    }

    private func logStats() {
        guard screen == .picture else { return }
        let t = LinkConnection.clock()
        let dt = max(t - statsAt, 0.001)
        let origin = statsAt
        statsAt = t
        let v = video.takeStats()
        let c = connection?.statsSnapshot(resetWindow: true) ?? LinkConnectionStats()
        let mbit = Double(v.bytes &- statsBytes) * 8 / dt / 1e6
        statsBytes = v.bytes
        let d = v.decoder
        let handoff = video.usesDecoder ? d.toHandoff : v.toEnqueue
        var line = String(format: "stats %.1fs | video received=%d key=%d bytes=%dKB %.2fMbit/s enqueued=%d gateDropped=%d notReady=%d flushes=%d layerFailures=%d sampleFailures=%d layer=%d",
                          dt, v.received, v.keyFrames, Int(v.bytes / 1024), mbit, video.usesDecoder ? d.decoded : v.enqueued, v.gateDropped,
                          video.usesDecoder ? d.notReady : v.notReady, v.flushes + d.layerFlushes, v.layerFailures, v.sampleFailures, video.layer.status.rawValue)
        if video.usesDecoder {
            line += " | decoder decoded=\(d.decoded) errors=\(d.errors) sessions=\(d.sessionsMade) staleDropped=\(d.staleDropped) waitingDropped=\(d.waitingDropped) overflows=\(v.backlogOverflows) skippedToKey=\(v.backlogSkips)"
        } else {
            line += " | direct path"
        }
        line += " | gap=\(v.gap.text) ptsGap=\(v.ptsGap.text) jitter=\(v.jitter.text) recv>handoff=\(handoff.text)"
        if video.usesDecoder { line += " decode=\(d.decode.text)" }
        line += " | hist gap[\(v.gap.histogramText)] jitter[\(v.jitter.histogramText)] recv>handoff[\(handoff.histogramText)]"
        if video.usesDecoder { line += " decode[\(d.decode.histogramText)]" }
        line += " rtt[\(c.rtt.histogramText)]"
        line += " | over100ms@ms gap=\(v.gap.spikeText(since: origin)) jitter=\(v.jitter.spikeText(since: origin)) rtt=\(c.rtt.spikeText(since: origin)) recv>handoff=\(handoff.spikeText(since: origin))"
        let cur = cursor.counts
        line += " | cursor img=\(cur.images) move=\(cur.moves)"
        line += " | \(audio.statsText) chunks=\(audio.chunks)"
        line += " | rtt=\(c.rtt.text)"
        line += " | sent down=\(sent.down) move=\(sent.move) up=\(sent.up) frame=\(sent.touchFrame) cancel=\(sent.touchCancel) notSent=\(sent.notSent) mouse=\(sent.mouse) key=\(sent.key) needKey=\(sent.needKey) acks=\(acks.value)"
        line += " | target=\(bitrateMbit)Mbit/s edgeInset=\(Int(edgeInset))pt"
        line += " | transport=\(connection?.transport.rawValue ?? "-")"
        line += " | cancelled=\(cancelled) nearCorner=\(cancelledNearCorner)"
        line += " | pointerLock=\(input.lockHeld ? "held" : "not held") phone=\(phoneState)"
        ScreenLog.log("stats", line)
    }

    /// The phone's machine stopped, or the owner chose Disconnect.
    private func endLink(retry again: Bool) {
        ScreenLog.log("connect", "end link retry=\(again)")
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
        guard connection != nil, let sentPx = sentSize else { return }
        let now = ScreenMetrics.pixels(points: pictureArea.size, scale: scale)
        guard now != sentPx else { return }
        metricsTask?.cancel()
        metricsTask = Task { [weak self] in
            try? await Task.sleep(nanoseconds: 250_000_000) // a rotation sends several sizes
            guard !Task.isCancelled else { return }
            self?.sendHello()
        }
    }

    /// The window minus the margin: the guest's picture area, in points.
    var pictureArea: CGRect { PictureInset.area(in: points, inset: edgeInset) }

    private func sendHello() {
        guard let connection else { return }
        let area = pictureArea
        let px = ScreenMetrics.pixels(points: area.size, scale: scale)
        sentSize = px
        ScreenLog.log("connect", "hello sent \(px.width)x\(px.height) scale=\(scale) window=\(Self.text(CGPoint(x: points.width, y: points.height))) picture=\(Self.text(area)) inset=\(edgeInset)pt")
        connection.send(.hello(version: LinkMessage.protocolVersion, width: px.width, height: px.height, scale: Float(scale), hevc: true))
        sendBitrate("after hello")
        sendChroma("after hello")
    }

    private func sendChroma(_ why: String) {
        guard let connection else { return }
        ScreenLog.log("config", "chroma wish \(chroma422 ? "4:2:2" : "4:2:0") sent to the phone (\(why))")
        connection.send(.videoChroma(mode: ChromaChoice.mode(chroma422)))
    }

    /// The owner turns "Sharper colour" on or off. It is kept, and sent at once when linked.
    func setChroma422(_ on: Bool) {
        guard on != chroma422 else { return }
        ChromaChoice.save(on)
        chroma422 = on
        ScreenLog.log("config", "sharper colour \(on ? "on" : "off") (changed by the owner, screen=\(screen))")
        sendChroma("changed")
        if showsDisconnect { revealDisconnect() }
    }

    /// The decoder cannot do a 4:2:2 stream: back to standard colour, and a key frame of the new stream.
    private func chromaUndecodable(status: Int32) {
        ScreenLog.log("video", "4:2:2 not decodable here (status \(status)): back to 4:2:0")
        ChromaChoice.save(false)
        chroma422 = false
        sendChroma("decoder fallback")
        ScreenLog.log("keyframe", "needKeyframe sent: 4:2:2 not decodable")
        send(.needKeyframe)
    }

    private func sendBitrate(_ why: String) {
        guard let connection else { return }
        ScreenLog.log("config", "bitrate target \(bitrateMbit) Mbit/s sent to the phone (\(why))")
        connection.send(.videoBitrate(bps: BitrateChoice.bps(bitrateMbit)))
    }

    /// The owner picks a quality. It is kept, and sent at once when linked.
    func setBitrate(mbit: Int) {
        let v = BitrateChoice.clamp(mbit)
        guard v != bitrateMbit else { return }
        BitrateChoice.save(v)
        bitrateMbit = v
        ScreenLog.log("config", "bitrate target \(v) Mbit/s (changed by the owner, screen=\(screen))")
        sendBitrate("changed")
        if showsDisconnect { revealDisconnect() } // keep the panel open while the picker is used
    }

    /// Called from the scene delegate at each geometry change. The same text goes to screen.log under `[window]`.
    func windowChanged(_ report: WindowReport, why: String) {
        if windowFillsScreen != report.fillsScreen { windowFillsScreen = report.fillsScreen }
        if orientationLocked != report.orientationLocked { orientationLocked = report.orientationLocked }
        ScreenLog.log("window", "\(why): \(report.text)")
    }

    // MARK: owner's actions

    /// The hidden exit: a four-finger tap.
    func revealDisconnect() {
        showsDisconnect = true
        hideDisconnect?.cancel()
        hideDisconnect = Task { [weak self] in
            try? await Task.sleep(nanoseconds: 6_000_000_000)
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

    // MARK: pairing (the system's picker does it)

    /// The owner chose a phone in the system picker. The system paired it: connect at once.
    func awarePicked(_ e: AwareEndpoint) {
        ScreenLog.log("aware", "picker chose \(e.name ?? "a phone") device=\(e.deviceID)")
        autoConnect = true
        guard active, screen == .waiting, connection == nil else { return }
        startBrowsing()
        connectAware(e, force: true)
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
