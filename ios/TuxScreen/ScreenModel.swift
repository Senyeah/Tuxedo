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
    /// The owner's picture quality in Mbit/s. The phone gets it after each hello and at each change.
    @Published private(set) var bitrateMbit = BitrateChoice.load()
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
    private let p2pBrowser = LinkBrowser(peerToPeer: true)
    private var infraResults: [LinkEndpoint] = []
    private var p2pResults: [LinkEndpoint] = []
    private var discovery = LinkDiscoveryPolicy()
    private var netWatch = AWDLWatch()
    private let wifi = LinkWiFiMonitor.shared
    private var wifiObserver: Int?
    private var defaultsObserver: NSObjectProtocol?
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
        screen = known.isEmpty ? .pairing : .waiting
        input = InputHub { [weak self] m in self?.send(m) }
        ScreenLog.log("config", "bitrate target \(bitrateMbit) Mbit/s (stored \(UserDefaults.standard.object(forKey: BitrateChoice.defaultsKey) == nil ? "none, default" : "yes")) edgeInset=\(edgeInset)pt p2p=\(LinkP2PMode.current.rawValue) decode=\(video.usesDecoder ? "VTDecompressionSession" : "direct")")
        video.onNeedKeyframe = { [weak self] why in
            ScreenLog.log("keyframe", "needKeyframe sent: \(why)")
            self?.send(.needKeyframe)
        }
        ScreenLog.log("boot", "screen=\(screen) peers=\(known.map { "\($0.name)/\($0.id.prefix(8))" }) device=\(store.localDeviceID().prefix(8))")
        for (b, net) in [(browser, LinkNet.infra), (p2pBrowser, LinkNet.p2p)] {
            b.onResults = { [weak self] results in
                DispatchQueue.main.async { MainActor.assumeIsolated { self?.found(results, from: net) } }
            }
            b.onFailed = { [weak self] why in
                NSLog("screen browse: %@", why)
                ScreenLog.log("browse", "FAILED net=\(net.rawValue) error=\(why)")
                DispatchQueue.main.async { MainActor.assumeIsolated { self?.browseFailed() } }
            }
        }
        LinkNetRegistry.shared.onChange = { c in ScreenLog.log("net", "p2pObjects=\(c.text) all=\(c.totalText) p2pEverUsed=\(LinkNetRegistry.shared.p2pEverUsed)") }
        wifiObserver = wifi.observe { [weak self] r in MainActor.assumeIsolated { self?.wifiChanged(r) } }
        defaultsObserver = NotificationCenter.default.addObserver(forName: UserDefaults.didChangeNotification, object: nil, queue: .main) { [weak self] _ in
            MainActor.assumeIsolated { self?.modeMaybeChanged() }
        }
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
            cancelPairing()
            if screen == .picture { screen = .waiting }
            applyScreen()
        }
    }

    // MARK: browsing

    private func startBrowsing() {
        // No browser while a connection exists: it keeps AWDL on, and AWDL costs the link its steady delay.
        guard active, !browsing, screen != .picture, connection == nil else { return }
        discovery = LinkDiscoveryPolicy()
        discovery.begin(hasInfraWiFi: wifi.current?.has)
        ScreenLog.log("browse", "start p2pMode=\(discovery.mode.rawValue) infraWiFi=\(wifi.current.map { "\($0.has)" } ?? "unknown")")
        browsing = true
        lastResults = []
        infraResults = []
        p2pResults = []
        applyBrowsers()
        logNet("browse start")
    }

    /// A phone result this screen can use now: a paired phone's link listener, or any pairing listener on the pairing screen.
    private func isMatch(_ e: LinkEndpoint) -> Bool {
        if screen == .pairing { return e.mode == .pair }
        return e.mode == .link && e.forScreenID == store.localDeviceID() && store.key(peerID: e.deviceID) != nil
    }

    /// Runs the browsers the policy wants now: infra always, peer-to-peer only with no infrastructure Wi-Fi or the Direct link switch.
    private func applyBrowsers() {
        let want = discovery.browsers()
        if want.contains(.infra) { browser.start() } else { browser.stop() }
        if want.contains(.p2p) {
            if !p2pBrowser.isRunning {
                p2pBrowser.start()
                ScreenLog.log("net", "p2p browser started: \(discovery.p2pReason)")
            }
        } else if p2pBrowser.isRunning {
            p2pBrowser.stop()
            p2pResults = []
            ScreenLog.log("net", "p2p browser stopped")
        }
    }

    private func wifiChanged(_ r: LinkWiFiMonitor.Reading) {
        ScreenLog.log("net", "infraWiFi=\(r.has) (\(r.text))")
        discovery.wifi(r.has)
        guard browsing else { return }
        applyBrowsers()
        reMerge()
        logNet("wifi changed")
    }

    /// The Direct link switch writes UserDefaults. Apply a new mode at once.
    private func modeMaybeChanged() {
        let m = LinkP2PMode.current
        guard m != discovery.mode else { return }
        ScreenLog.log("net", "link.p2p=\(m.rawValue)")
        discovery.setMode(m)
        guard browsing else { return }
        applyBrowsers()
        reMerge()
        logNet("mode changed")
    }

    private func logNet(_ why: String) {
        let s = netWatch.sample()
        ScreenLog.log("net", "\(why): \(s.text) addressed=\(s.addressed) p2pObjects=\(LinkNetRegistry.shared.counts.text) p2pEverUsed=\(LinkNetRegistry.shared.p2pEverUsed)")
        if let c = s.change { ScreenLog.log("net", c) }
    }

    private func stopBrowsing() {
        guard browsing else { return }
        ScreenLog.log("browse", "stop")
        browsing = false
        browser.stop()
        p2pBrowser.stop()
        discovery.end()
        lastResults = []
        infraResults = []
        p2pResults = []
        phones = []
    }

    private func browseFailed() {
        // The browser died (for example, no local network access). Start it again after a pause.
        guard browsing else { return }
        stopBrowsing()
        browsing = false
        retry?.cancel()
        retry = Task { [weak self] in
            try? await Task.sleep(nanoseconds: 1_000_000_000)
            guard !Task.isCancelled else { return }
            self?.startBrowsing()
        }
    }

    private func found(_ results: [LinkEndpoint], from source: LinkNet) {
        guard browsing else { return }
        if source == .infra { infraResults = results } else if p2pBrowser.isRunning { p2pResults = results }
        reMerge(from: source)
    }

    private func reMerge(from source: LinkNet = .infra) {
        // The same service can come from both browsers. Keep one of each (phone, mode, screen, net), the infra browser's first.
        var seen = Set<String>()
        let merged = (infraResults + p2pResults).filter {
            seen.insert("\($0.deviceID)|\($0.mode.rawValue)|\($0.forScreenID ?? "-")|\($0.net.rawValue)").inserted
        }
        let text = merged.map { "\($0.name) id=\($0.deviceID.prefix(8)) mode=\($0.mode.rawValue) net=\($0.net.rawValue) on=\($0.interfaceNames.joined(separator: ",")) for=\($0.forScreenID?.prefix(8).description ?? "-")" }.sorted()
        if text.joined() != lastBrowse {
            lastBrowse = text.joined()
            ScreenLog.log("browse", "results (\(merged.count)) from \(source.rawValue) browser: \(text.isEmpty ? "none" : text.joined(separator: "; "))")
        }
        lastResults = merged
        var onePhone = Set<String>()
        // One row for each phone, its infra service first.
        phones = merged.filter { $0.mode == .pair }.sorted { ($0.net == .infra ? 0 : 1, $0.name) < ($1.net == .infra ? 0 : 1, $1.name) }
            .filter { onePhone.insert($0.deviceID).inserted }.sorted { $0.name < $1.name }
        tryConnect()
    }

    // MARK: connecting

    private func tryConnect() {
        guard active, autoConnect, screen == .waiting, connection == nil else { return }
        // Each paired iPad has its own phone listener, marked with `for`. An old phone without it is not matched.
        let candidates = lastResults.filter { isMatch($0) }
        guard let choice = discovery.choose(candidates.map { .init(id: $0.deviceID, net: $0.net) }),
              let phone = candidates.first(where: { $0.deviceID == choice.id && ($0.net == .p2p) == choice.p2p })
                ?? candidates.first(where: { $0.deviceID == choice.id }),
              let key = store.key(peerID: phone.deviceID) else { return }
        generation += 1
        let gen = generation
        cursor.begin(gen)
        ScreenLog.log("connect", "attempt phone=\(phone.name) id=\(phone.deviceID.prefix(8)) gen=\(gen) net=\(phone.net.rawValue) peerToPeer=\(choice.p2p) foundOn=\(phone.interfaceNames)")
        if choice.p2p { ScreenLog.log("net", "p2p connection started: \(discovery.p2pReason)") }
        let c = LinkBrowser.connect(to: phone, psk: key, identity: store.localDeviceID(), peerToPeer: choice.p2p)
        connection = c
        stopBrowsing()
        logNet("connect start")
        c.onPath = { info, initial in
            ScreenLog.log("path", "\(initial ? "at ready" : "changed") phone=\(phone.name) foundOn=\(phone.interfaceNames) net=\(phone.net.rawValue) peerToPeer=\(choice.p2p) p2pMode=\(LinkP2PMode.current.rawValue) \(info.text)")
        }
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
            ScreenLog.log("connect", "tls ready")
            sendHello()
        case let .closed(reason):
            ScreenLog.log("connect", "closed reason=\(reason ?? "closed by this side") screen=\(screen)")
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
        cursor.end()
        if connection != nil { ScreenLog.log("connect", "drop connection") }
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
            audio.push(data)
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
        line += " | audio chunks=\(audio.chunks) queued=\(audio.queuedMillis)ms drops=\(audio.drops)"
        line += " | rtt=\(c.rtt.text)"
        line += " | sent down=\(sent.down) move=\(sent.move) up=\(sent.up) frame=\(sent.touchFrame) cancel=\(sent.touchCancel) notSent=\(sent.notSent) mouse=\(sent.mouse) key=\(sent.key) needKey=\(sent.needKey) acks=\(acks.value)"
        line += " | target=\(bitrateMbit)Mbit/s edgeInset=\(Int(edgeInset))pt"
        let net = netWatch.sample()
        line += " | \(net.text) p2pObjects=\(LinkNetRegistry.shared.counts.text) p2pEverUsed=\(LinkNetRegistry.shared.p2pEverUsed)"
        if let c = net.change { ScreenLog.log("net", c) }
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
        let p2p = phone.net == .p2p && discovery.p2pAllowed
        if p2p { ScreenLog.log("net", "p2p pairing connection started: \(discovery.p2pReason)") }
        let session = PairingSession(endpoint: phone.endpoint, deviceID: store.localDeviceID(), name: UIDevice.current.name, peerToPeer: p2p)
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
            ScreenLog.log("pairing", "FAILED error=\(why)")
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
            ScreenLog.log("pairing", "accepted by \(phone?.name ?? "?")")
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
            ScreenLog.log("pairing", "rejected")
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
