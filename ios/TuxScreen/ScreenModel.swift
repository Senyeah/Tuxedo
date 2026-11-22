// SPDX-License-Identifier: GPL-2.0-or-later
import GameController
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
    /// The cog and the keyboard button over the picture, from a four-finger tap until a few seconds without use.
    @Published private(set) var controlsVisible = false
    /// The settings panel is open, on either screen.
    @Published private(set) var settingsOpen = false
    /// Everything the owner chose (UserDefaults `screen.*`). The phone gets what it needs after each hello and at each change.
    /// The decoder turns `chroma422` off if this iPad cannot decode 4:2:2: the panel shows it.
    @Published private(set) var settings = ScreenSettings.load()
    /// The Link section of the panel, from the stats timer.
    @Published private(set) var linkStatus = LinkStatus()
    /// The guest's sound outputs and its default, as the phone last said. "Play sound on" shows these.
    @Published private(set) var soundDevices = SoundDevicesState()
    /// The display that has the picture's place, when one is connected to this iPad (see DisplaySet).
    @Published private(set) var display: ExternalDisplayInfo?
    /// Where the picture is shown. A display takes it at once and gives it back when it goes.
    @Published private(set) var target = PictureTarget.padScreen
    /// The system keyboard shows over the picture.
    @Published private(set) var padKeyboardOpen = false
    /// A hardware keyboard is connected to this iPad.
    @Published private(set) var padHardware = GCKeyboard.coalesced != nil
    /// What iPadOS does to the wheel, learned from its scroll gestures (nil until then).
    @Published private(set) var learnedScrollReverse: Bool? = ScrollLearning.load()

    /// A display is connected to this iPad. The phone adds or drops the "iPad display" sound output with it.
    var displayConnected: Bool { display != nil }
    /// The picture runs and it is on the display: this iPad's screen is a trackpad.
    var relayActive: Bool { RelayLogic.trackpadMode(target: target, pictureShown: screen == .picture) }
    /// A finger is down on the picture's touch surface (the iPad's own screen).
    var contactDown = false

    var bitrateMbit: Int { settings.bitrateMbit }
    var chroma422: Bool { settings.chroma422 }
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
    private let dimmer = ScreenDimmer()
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
    private var hideControls: Task<Void, Never>?
    private var debounce = SendDebounce()
    private var debounceTask: Task<Void, Never>?
    private var logLater: [String: Task<Void, Never>] = [:]
    private var scrollLearner = ScrollLearner(reverse: ScrollLearning.load())
    private var intent = KeyboardIntent()
    private var phoneKeyboard = (hardware: false, wanted: false)
    private var audioDevice: UInt8?
    private var lastDecision = ""
    private var signalDbm: Double?
    private var keyboardObservers: [NSObjectProtocol] = []
    private var metricsTask: Task<Void, Never>?
    private var points = CGSize(width: 1024, height: 768)
    private var scale: CGFloat = 2
    private var sentHello: RelayLogic.Hello?
    private var displays = DisplaySet()
    private var relayWas = false
    private var padCounts = PadCounts()
    private(set) weak var scene: UIWindowScene?
    private var sent = SentCounts()
    private var statsTask: Task<Void, Never>?
    private var statsAt: TimeInterval = 0
    private var statsBytes: UInt64 = 0
    private var lastBrowse = ""
    private var cancelled = 0
    private var cancelledNearCorner = 0
    private let acks = AckCounter()
    private var panEvents = 0

    /// A count that the decoder's queue and the main thread both touch.
    private final class AckCounter {
        private let lock = NSLock()
        private var n = 0
        func increment() { lock.lock(); n += 1; lock.unlock() }
        var value: Int { lock.lock(); defer { lock.unlock() }; return n }
    }

    /// What the trackpad did, for the first few log lines of each kind and the stats line.
    private struct PadCounts {
        var move = 0, scroll = 0, left = 0, right = 0, reveal = 0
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
        ScreenLog.log("config", "settings \(Self.text(settings)) learnedScrollReverse=\(learnedScrollReverse.map(String.init) ?? "none")")
        audio.setGain(SoundSettings.gain(on: settings.soundOn, volume: settings.volume))
        dimmer.screen = { [weak self] in self?.scene?.screen }
        AudioRouteLog.start()
        input.onVerticalScroll = { [weak self] v in self?.scrollRaw(v) }
        applyInput()
        let center = NotificationCenter.default
        keyboardObservers = [
            center.addObserver(forName: .GCKeyboardDidConnect, object: nil, queue: .main) { [weak self] _ in
                MainActor.assumeIsolated { self?.padHardwareChanged() }
            },
            center.addObserver(forName: .GCKeyboardDidDisconnect, object: nil, queue: .main) { [weak self] _ in
                MainActor.assumeIsolated { self?.padHardwareChanged() }
            },
        ]
        video.onChromaFailure = { [weak self] status in self?.chromaUndecodable(status: status) }
        video.onNeedKeyframe = { [weak self] why in
            ScreenLog.log("keyframe", "needKeyframe sent: \(why)")
            self?.send(.needKeyframe)
        }
        #if DEBUG
        // Simulator layout check: the link does not work there, so the trackpad screen is shown with no picture.
        if UserDefaults.standard.bool(forKey: "screen.previewRelay") {
            display = ExternalDisplayInfo(pixels: CGSize(width: 3840, height: 2160), nativeScale: 1, modes: [], hz: 60)
            target = .externalDisplay
            screen = .picture
            controlsVisible = true
        }
        #endif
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
        dimmer.sceneReady()
    }

    // MARK: foreground

    func setActive(_ on: Bool) {
        guard active != on else { return }
        active = on
        ScreenLog.log("app", "active=\(on) screen=\(screen) target=\(target)")
        updateDim(why: on ? "app active" : "app inactive")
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
        signalDbm = nil
        cursor.begin(gen)
        connection = c
        stopBrowsing()
        transport.connected(c.transport)
        let kind = c.transport.rawValue
        c.onPath = { info, initial in
            ScreenLog.log("path", "\(initial ? "at ready" : "changed") phone=\(phoneName) transport=\(kind) \(info.text)")
        }
        c.onMetrics = { [weak self] text in
            ScreenLog.log("link", text)
            let signal = LinkStatus.signal(inMetrics: text)
            DispatchQueue.main.async { MainActor.assumeIsolated { if self?.generation == gen { self?.signalDbm = signal } } }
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
            let kind = connection?.transport
            ScreenLog.log("connect", "link ready transport=\(kind?.rawValue ?? "?")")
            // First on a Wi-Fi Aware link: tell the phone who this iPad is. It answers with the key of the fallback link.
            if kind == .aware { connection?.send(.peerIdentity(deviceID: store.localDeviceID(), name: UIDevice.current.name)) }
            sendSettingsAfterHello()
            recomputeKeyboard(why: "link ready")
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
        sentHello = nil
        debounce.clear()
        debounceTask?.cancel()
        metricsTask?.cancel()
        intent.reset()
        contactDown = false
        phoneKeyboard = (false, false)
        linkStatus = LinkStatus()
        if soundDevices != SoundDevicesState() { ScreenLog.log("sound", "the link ended: the guest's outputs are unknown again") }
        soundDevices = SoundDevicesState()
        audioDevice = nil
        recomputeKeyboard(why: "link ended")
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
        case let .audioFormat(rate, channels, device):
            if audioDevice != device {
                ScreenLog.log("sound", "playing the guest's \(SoundDevice(wire: device)?.title ?? "output \(device)") output, \(rate) Hz, \(channels) ch")
                audioDevice = device
            }
            audio.start(rate: Int(rate), channels: Int(channels))
        case let .soundDevices(devices, current, helper):
            let next = SoundDevicesState(known: true, devices: devices, current: current, helper: helper)
            if next != soundDevices {
                ScreenLog.log("sound", "the guest lists \(SoundDevice.devices(in: devices).map(\.title).joined(separator: ", ")); default \(SoundDevice(wire: current)?.title ?? "none"); sound helper \(helper)")
                soundDevices = next
            }
        case let .audio(data):
            audio.push(data, arrived: arrived)
        case .fallbackKey:
            // Only a Wi-Fi Aware link carries keys: the system encrypts it.
            guard connection?.transport == .aware, let peer = LinkKeyExchange.screenReceive(m, store: store) else { break }
            ScreenLog.log("connect", "fallback key stored for phone \(peer.name) id=\(peer.id.prefix(8)) received over aware")
            peers = store.peers()
        case let .keyboardState(hardware, wanted):
            if phoneKeyboard != (hardware, wanted) {
                ScreenLog.log("keyboard", "state from the phone hardware=\(hardware) textWanted=\(wanted)")
                phoneKeyboard = (hardware, wanted)
            }
            recomputeKeyboard(why: "phone state")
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
        line += " | target=\(bitrateMbit)Mbit/s edgeInset=\(Int(edgeInset))pt target=\(target) resolution=\(settings.resolution(for: target).rawValue)% scale=\(sentHello.map { "\($0.scale)" } ?? "-")"
        line += " | transport=\(connection?.transport.rawValue ?? "-")"
        line += " | cancelled=\(cancelled) nearCorner=\(cancelledNearCorner)"
        line += " | pointerLock=\(input.lockHeld ? "held" : "not held") phone=\(phoneState)"
        if relayActive { line += " | trackpad move=\(padCounts.move) scroll=\(padCounts.scroll) left=\(padCounts.left) right=\(padCounts.right)" }
        ScreenLog.log("stats", line)
        let colour = video.facts.map { "\($0.chromaText) \($0.bitDepth) bit" }
        let status = LinkStatus(transport: connection?.transport == .aware ? "Wi-Fi Aware" : "Network", signalDbm: signalDbm,
                                rttMs: c.rtt.count > 0 ? c.rtt.mean * 1000 : nil, fps: Double(video.usesDecoder ? d.decoded : v.enqueued) / dt,
                                mbit: mbit, size: videoSize == .zero ? nil : videoSize, colour: colour)
        if status != linkStatus { linkStatus = status }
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
    /// In trackpad mode the iPad's size does not matter: the display's does.
    func updateMetrics(points: CGSize, scale: CGFloat) {
        guard points.width > 0, points.height > 0 else { return }
        self.points = points
        self.scale = scale
        guard connection != nil, sentHello != nil, RelayLogic.needsHello(sent: sentHello, next: currentHello()) else { return }
        noteSend(.hello) // a rotation sends several sizes: the wait covers them
    }

    /// The window minus the margin: the guest's picture area, in points.
    var pictureArea: CGRect { PictureInset.area(in: points, inset: edgeInset) }

    /// The size and scale the guest gets for the target now.
    func currentHello() -> RelayLogic.Hello {
        RelayLogic.hello(target: target, settings: settings, padArea: pictureArea.size, padScale: scale, display: display)
    }

    /// The size and scale the guest gets. The first one starts the link; a later one changes the running guest screen.
    private func sendHello(_ why: String) {
        guard let connection else { return }
        let area = pictureArea
        let v = currentHello()
        sentHello = v
        let shown = target == .externalDisplay ? "display=\(display.map { "\(Int($0.pixels.width))x\(Int($0.pixels.height))" } ?? "-")" : "picture=\(Self.text(area)) inset=\(edgeInset)pt"
        ScreenLog.log("connect", "hello sent \(v.width)x\(v.height) scale=\(v.scale) target=\(target) resolution=\(settings.resolution(for: target).rawValue)% scaleChoice=\(settings.guestScale(for: target).map { "\($0)" } ?? "auto") window=\(Self.text(CGPoint(x: points.width, y: points.height))) \(shown) (\(why))")
        connection.send(.hello(version: LinkMessage.protocolVersion, width: v.width, height: v.height, scale: v.scale, hevc: true))
    }

    /// A second hello at once, when the target's size or scale is not the one the guest has. True when sent.
    @discardableResult
    private func resendHelloIfNeeded(_ why: String) -> Bool {
        guard connection != nil, sentHello != nil, RelayLogic.needsHello(sent: sentHello, next: currentHello()) else { return false }
        debounce.cancel(.hello)
        sendHello(why)
        return true
    }

    /// After the first hello: the owner's picture, colour and keyboard wishes.
    private func sendSettingsAfterHello() {
        sendHello("link ready")
        for what in [SettingsSend.bitrate, .chroma, .keyboard] { sendSetting(what, why: "after hello") }
        if displayConnected { connection?.send(.displayAttached(true)) }
    }

    private func sendSetting(_ what: SettingsSend, why: String) {
        guard let connection else { return }
        if what == .hello { sendHello(why); return }
        guard let m = what.message(settings, padHardware: padHardware) else { return }
        switch what {
        case .bitrate: ScreenLog.log("config", "bitrate target \(bitrateMbit) Mbit/s sent to the phone (\(why))")
        case .chroma: ScreenLog.log("config", "chroma wish \(chroma422 ? "4:2:2" : "4:2:0") sent to the phone (\(why))")
        case .keyboard: ScreenLog.log("keyboard", "prefs sent wish=\(settings.keyboardWish == .pad ? "ipad" : "iphone") hide=\(settings.hideKeyboardWithHardware) padHardware=\(padHardware) (\(why))")
        case .hello: break
        }
        connection.send(m)
    }

    /// A change goes to the phone at once or after its wait (SettingsSend.delay), and only when linked. Else the next hello carries it.
    private func noteSend(_ what: SettingsSend) {
        guard connection != nil else { return }
        if what.delay == 0 {
            sendSetting(what, why: "changed")
            return
        }
        debounce.note(what, now: LinkConnection.clock())
        scheduleDebounce()
    }

    private func scheduleDebounce() {
        debounceTask?.cancel()
        guard let at = debounce.nextDue else { return }
        debounceTask = Task { [weak self] in
            let wait = at - LinkConnection.clock()
            if wait > 0 { try? await Task.sleep(nanoseconds: UInt64(wait * 1e9) + 1_000_000) }
            guard !Task.isCancelled, let self else { return }
            for what in self.debounce.take(now: LinkConnection.clock()) { self.sendSetting(what, why: "changed, after the wait") }
            self.scheduleDebounce()
        }
    }

    /// The decoder cannot do a 4:2:2 stream: back to standard colour, and a key frame of the new stream.
    private func chromaUndecodable(status: Int32) {
        ScreenLog.log("video", "4:2:2 not decodable here (status \(status)): back to 4:2:0")
        settings.chroma422 = false
        settings.save()
        sendSetting(.chroma, why: "decoder fallback")
        ScreenLog.log("keyframe", "needKeyframe sent: 4:2:2 not decodable")
        send(.needKeyframe)
    }

    /// Called from the scene delegate at each geometry change. The same text goes to screen.log under `[window]`.
    func windowChanged(_ report: WindowReport, why: String) {
        if windowFillsScreen != report.fillsScreen { windowFillsScreen = report.fillsScreen }
        if orientationLocked != report.orientationLocked { orientationLocked = report.orientationLocked }
        ScreenLog.log("window", "\(why): \(report.text)")
    }

    // MARK: owner's actions

    /// A four-finger tap: the cog appears, or goes away. Not while the panel is open.
    func toggleControls() {
        guard !settingsOpen else { return }
        if controlsVisible {
            hideControls?.cancel()
            controlsVisible = false
        } else {
            controlsVisible = true
            keepControls()
        }
        ScreenLog.log("controls", "cog \(controlsVisible ? "shown" : "hidden") (four-finger tap)")
    }

    /// Any use of the cog or the panel restarts the wait.
    private func keepControls() {
        hideControls?.cancel()
        guard controlsVisible, !settingsOpen else { return }
        hideControls = Task { [weak self] in
            try? await Task.sleep(nanoseconds: 5_000_000_000)
            guard !Task.isCancelled, let self, !self.settingsOpen else { return }
            self.controlsVisible = false
            ScreenLog.log("controls", "cog hidden (5 s without use)")
        }
    }

    func openSettings() {
        guard !settingsOpen else { return }
        settingsOpen = true
        hideControls?.cancel()
        ScreenLog.log("controls", "settings opened (screen=\(screen))")
        updateDim(why: "settings opened")
        applyInput()
        notifyScreenChanged()
    }

    func closeSettings() {
        guard settingsOpen else { return }
        settingsOpen = false
        ScreenLog.log("controls", "settings closed")
        updateDim(why: "settings closed")
        applyInput()
        notifyScreenChanged()
        keepControls()
    }

    func disconnect() {
        hideControls?.cancel()
        controlsVisible = false
        settingsOpen = false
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

    // MARK: display and trackpad

    /// A display was connected to the iPad. `modes` and `chosen` are for the log.
    func displayDidConnect(_ id: UUID, _ info: ExternalDisplayInfo, modes: String, chosen: String) {
        ScreenLog.log("display", "connected id=\(id.uuidString.prefix(8)) \(info.text) modes=\(modes) chosen=\(chosen)")
        if !displays.connect(id, info) { ScreenLog.log("display", "not used for the picture: another display has it (\(displays.count) connected)") }
        displayChanged(reason: "display connected", logAudio: true)
    }

    /// The display's mode changed.
    func displayDidChange(_ id: UUID, _ info: ExternalDisplayInfo, modes: String, chosen: String) {
        guard displays.update(id, info) else { return }
        ScreenLog.log("display", "mode changed id=\(id.uuidString.prefix(8)) \(info.text) modes=\(modes) chosen=\(chosen)")
        displayChanged(reason: "display mode changed", logAudio: false)
    }

    func displayDidDisconnect(_ id: UUID) {
        let changed = displays.disconnect(id)
        ScreenLog.log("display", "disconnected id=\(id.uuidString.prefix(8)) (\(displays.count) left)")
        guard changed else { return }
        displayChanged(reason: "display disconnected", logAudio: true)
    }

    /// The display that holds the picture's place.
    func holdsPicture(_ id: UUID) -> Bool { displays.selectedID == id }

    private func displayChanged(reason: String, logAudio: Bool) {
        let was = display != nil
        display = displays.selected
        if (display != nil) != was {
            ScreenLog.log("sound", "a display is \(display != nil ? "connected to" : "gone from") this iPad (\(reason))")
            connection?.send(.displayAttached(display != nil))
        }
        if logAudio { AudioRouteLog.logNow(reason, thenAfter: 1) }
        let next = RelayLogic.target(displayPresent: display != nil)
        guard next != target else {
            // Same target: a new size of the display needs a new hello.
            if display != nil { resendHelloIfNeeded(reason) }
            return
        }
        ScreenLog.log("target", "\(target) -> \(next) (\(reason); display \(display?.text ?? "none"), link \(connection == nil ? "none" : "up"), screen \(screen))")
        target = next
        let hello = resendHelloIfNeeded("target changed")
        // The picture goes to another layer. A new hello makes a new format and a key frame; without one, ask for the key frame.
        if !hello, connection != nil, screen == .picture {
            ScreenLog.log("keyframe", "needKeyframe sent: the picture moved to \(next)")
            send(.needKeyframe)
        }
        relayStateChanged(why: reason)
        notifyScreenChanged()
    }

    /// The trackpad mode starts or ends. It starts with the controls on show for a few seconds.
    private func relayStateChanged(why: String) {
        let now = relayActive
        guard now != relayWas else { return }
        relayWas = now
        ScreenLog.log("relay", "trackpad mode \(now ? "on" : "off") (\(why)) pointerLock=\(input.lockHeld ? "held" : "not held")")
        if now {
            if contactDown {
                ScreenLog.log("touch", "a finger was down when the trackpad started: touchCancel sent")
                send(.touchCancel)
                contactDown = false
            }
            padCounts = PadCounts()
            if !settingsOpen {
                controlsVisible = true
                keepControls()
            }
        } else {
            input.releasePad()
        }
        updateDim(why: "trackpad mode \(now ? "on" : "off")")
    }

    /// The layers of the picture and the cursor go to this view. The old view loses them.
    func attachPicture(to host: UIView, name: String) {
        guard video.layer.superlayer !== host.layer else { return }
        let moved = video.layer.superlayer != nil
        video.layer.removeFromSuperlayer()
        cursor.layer.removeFromSuperlayer()
        host.layer.addSublayer(video.layer)
        host.layer.addSublayer(cursor.layer)
        ScreenLog.log("view", "picture layers on \(name)\(moved ? " (moved)" : "")")
        if moved { video.layerMoved() }
    }

    /// What the trackpad decided. The first few of each kind go to the log.
    func trackpad(_ a: TrackpadGesture.Action) {
        func few(_ n: inout Int, _ text: @autoclosure () -> String) {
            n += 1
            if n <= 3 { ScreenLog.log("trackpad", "\(text()) #\(n)") }
        }
        switch a {
        case let .move(dx, dy):
            few(&padCounts.move, "move dx=\(String(format: "%.1f", dx)) dy=\(String(format: "%.1f", dy))")
            input.padMove(dx: dx, dy: dy)
        case let .scroll(wheel, pan):
            few(&padCounts.scroll, "scroll wheel=\(wheel) pan=\(pan)")
            input.padScroll(wheel: wheel, pan: pan)
        case let .button(mask, down):
            if down, mask == TrackpadGesture.left { few(&padCounts.left, "left button down (tap or hold)") }
            if down, mask == TrackpadGesture.right { few(&padCounts.right, "right button down (two-finger tap)") }
            input.padButton(mask: mask, down: down)
        case .reveal:
            few(&padCounts.reveal, "four-finger tap")
            toggleControls()
        }
    }

    /// A touch on the window, for the dimming.
    func noteTouch() { dimmer.touch() }

    private func updateDim(why: String) {
        dimmer.setEligible(relayActive && active && !settingsOpen && !padKeyboardOpen, why: why)
    }

    // MARK: screen

    private func applyScreen() {
        UIApplication.shared.isIdleTimerDisabled = screen == .picture
        if screen == .picture { input.attach() } else { input.detach() }
        if screen != .picture, controlsVisible { controlsVisible = false }
        relayStateChanged(why: "screen is \(screen)")
        notifyScreenChanged()
    }

    private func notifyScreenChanged() {
        NotificationCenter.default.post(name: .tuxScreenChanged, object: nil)
    }
}


// MARK: settings

extension ScreenModel {
    nonisolated static func text(_ s: ScreenSettings) -> String {
        "mouse=\(s.sendMouse) speed=\(s.pointerSpeed) scroll=\(s.scrollDirection.rawValue) swapAxes=\(s.swapScrollAxes) keyboard=\(s.sendKeyboard) "
            + "keyboardOn=\(s.keyboardWish == .pad ? "ipad" : "iphone") hideWithHardware=\(s.hideKeyboardWithHardware) bitrate=\(s.bitrateMbit) "
            + "resolution=\(s.resolution.rawValue)% scale=\(s.guestScale.map { "\($0)" } ?? "auto") displayResolution=\(s.displayResolution.rawValue)% displayScale=\(s.displayGuestScale.map { "\($0)" } ?? "auto") chroma422=\(s.chroma422) sound=\(s.soundOn) volume=\(s.volume)"
    }

    /// An optional shows its value, or "auto" when empty.
    nonisolated private static func valueText<T>(_ v: T) -> String {
        let m = Mirror(reflecting: v)
        guard m.displayStyle == .optional else { return "\(v)" }
        return m.children.first.map { "\($0.value)" } ?? "auto"
    }

    /// Sets one value, keeps it, and logs it. False when nothing changed. `quiet`: a slider logs once it rests.
    @discardableResult
    private func change<T: Equatable>(_ key: WritableKeyPath<ScreenSettings, T>, _ value: T, _ name: String, quiet: Bool = false) -> Bool {
        guard settings[keyPath: key] != value else { return false }
        settings[keyPath: key] = value
        settings.save()
        if quiet {
            logLater[name]?.cancel()
            logLater[name] = Task { [weak self] in
                try? await Task.sleep(nanoseconds: 400_000_000)
                guard !Task.isCancelled, let self else { return }
                ScreenLog.log("config", "\(name) \(Self.valueText(value)) (changed by the owner, screen=\(self.screen))")
            }
        } else {
            ScreenLog.log("config", "\(name) \(Self.valueText(value)) (changed by the owner, screen=\(screen))")
        }
        keepControls()
        return true
    }

    /// The guest scale the panel shows: the owner's pick, else what automatic gives for this screen and resolution.
    var effectiveGuestScale: Double { Double(currentHello().scale) }

    /// The panel's "Showing on" value.
    var targetText: String { RelayLogic.targetText(target, hello: display == nil ? nil : currentHello()) }

    func inputConfig() -> InputConfig {
        InputConfig(sendMouse: settings.sendMouse, sendKeyboard: settings.sendKeyboard, pointerSpeed: settings.pointerSpeed,
                    reverseScroll: settings.scrollDirection.reverses(learned: learnedScrollReverse), swapsAxes: settings.swapScrollAxes, paused: settingsOpen)
    }

    func applyInput() {
        input.apply(inputConfig())
        notifyScreenChanged()
    }

    func setSendMouse(_ on: Bool) { if change(\.sendMouse, on, "send mouse") { applyInput() } }
    func setPointerSpeed(_ v: Float) { if change(\.pointerSpeed, PointerSpeed.clamp(v), "pointer speed", quiet: true) { applyInput() } }
    func setScrollDirection(_ c: ScrollDirectionChoice) { if change(\.scrollDirection, c, "scroll direction") { applyInput() } }
    func setSwapScrollAxes(_ on: Bool) { if change(\.swapScrollAxes, on, "swap scroll axes") { applyInput() } }
    func setSendKeyboard(_ on: Bool) { if change(\.sendKeyboard, on, "send keyboard") { applyInput() } }

    func setKeyboardWish(_ w: KeyboardPlacement.Wish) {
        guard change(\.keyboardWish, w, "keyboard on") else { return }
        noteSend(.keyboard)
        recomputeKeyboard(why: "wish changed")
    }

    func setHideKeyboardWithHardware(_ on: Bool) {
        guard change(\.hideKeyboardWithHardware, on, "hide keyboard with hardware") else { return }
        noteSend(.keyboard)
        recomputeKeyboard(why: "hide setting changed")
    }

    /// The owner picks a quality. It is kept, and sent after a short wait when linked.
    func setBitrate(mbit: Int) { if change(\.bitrateMbit, BitrateChoice.clamp(mbit), "bitrate target (Mbit/s)") { noteSend(.bitrate) } }
    /// The choice goes to the target that shows the picture now. The other target keeps its own.
    func setResolution(_ r: ResolutionChoice) {
        let changed = target == .externalDisplay ? change(\.displayResolution, r, "display resolution (%)") : change(\.resolution, r, "resolution (%)")
        if changed { noteSend(.hello) }
    }

    func setGuestScale(_ v: Double?) {
        let changed = target == .externalDisplay ? change(\.displayGuestScale, v, "display guest scale") : change(\.guestScale, v, "guest scale")
        if changed { noteSend(.hello) }
    }
    func setChroma422(_ on: Bool) { if change(\.chroma422, on, "sharper colour") { noteSend(.chroma) } }

    /// "Play sound on": the guest makes this output its default. The panel shows the guest's own default once the phone reports it.
    func chooseSound(_ device: SoundDevice) {
        guard connection != nil, soundDevices.helper, SoundDevice.devices(in: soundDevices.devices).contains(device) else {
            ScreenLog.log("sound", "choice of \(device.title) refused (not linked, or the guest does not list it, or it has no sound helper)")
            return
        }
        ScreenLog.log("sound", "asked the guest to play on \(device.title)")
        connection?.send(.soundDefault(device: UInt8(device.rawValue)))
    }

    func setSoundOn(_ on: Bool) {
        if change(\.soundOn, on, "sound") { audio.setGain(SoundSettings.gain(on: settings.soundOn, volume: settings.volume)) }
    }

    func setVolume(_ v: Float) {
        if change(\.volume, SoundSettings.clampVolume(v), "volume", quiet: true) { audio.setGain(SoundSettings.gain(on: settings.soundOn, volume: settings.volume)) }
    }

    // MARK: scroll direction

    func scrollRaw(_ value: Float) {
        if let r = scrollLearner.raw(value, at: LinkConnection.clock()) { learnedScroll(r) }
    }

    func scrollPan(deltaY: Double) {
        panEvents += 1
        if panEvents <= 3 { ScreenLog.log("scroll", "iPadOS scroll gesture #\(panEvents) deltaY=\(deltaY)") }
        if let r = scrollLearner.pan(deltaY: deltaY, at: LinkConnection.clock()) { learnedScroll(r) }
    }

    private func learnedScroll(_ reverse: Bool) {
        ScreenLog.log("scroll", "learned iPadOS direction: \(reverse ? "natural" : "standard") (was \(learnedScrollReverse.map { $0 ? "natural" : "standard" } ?? "not learned"))")
        ScrollLearning.save(reverse)
        learnedScrollReverse = reverse
        applyInput()
    }

    // MARK: keyboard

    private func padHardwareChanged() {
        let now = GCKeyboard.coalesced != nil
        guard now != padHardware else { return }
        padHardware = now
        ScreenLog.log("keyboard", "hardware keyboard on the iPad: \(now)")
        noteSend(.keyboard)
        recomputeKeyboard(why: "hardware keyboard")
    }

    /// The owner's keyboard button. Only where the decision puts the keyboard on this iPad.
    func toggleKeyboard() {
        guard settings.keyboardWish == .pad else { return }
        guard keyboardMayShow else {
            ScreenLog.log("keyboard", "button ignored: \(lastDecision)")
            return
        }
        intent.toggle()
        keepControls()
        recomputeKeyboard(why: "button")
    }

    /// The system's hide key closed the keyboard.
    func keyboardHidBySystem() {
        guard padKeyboardOpen else { return }
        intent.hidBySystem()
        recomputeKeyboard(why: "system hide key")
    }

    /// Text from the on-screen keyboard, as key presses.
    func typeText(_ text: String) {
        var typed = 0
        for ch in text.unicodeScalars.map(Character.init) {
            guard let k = KeyText.key(for: ch) else { continue }
            input.type(usage: k.usage, shift: k.shift)
            typed += 1
        }
        if typed == 0, !text.isEmpty { ScreenLog.log("keyboard", "no key for the typed text") }
    }

    func typeBackspace() { input.type(usage: KeyText.backspace, shift: false) }

    private var keyboardInputs: KeyboardPlacement.Inputs {
        KeyboardPlacement.Inputs(linked: connection != nil, wish: settings.keyboardWish, hideWithHardware: settings.hideKeyboardWithHardware,
                                 phoneHardware: phoneKeyboard.hardware, padHardware: padHardware, wanted: true)
    }

    private var keyboardMayShow: Bool { KeyboardPlacement.venue(keyboardInputs) == .pad }

    /// Runs the decision again. The same inputs and the same function as the phone's (KeyboardPlacement).
    func recomputeKeyboard(why: String) {
        var i = keyboardInputs
        intent.update(wanted: phoneKeyboard.wanted, allowed: KeyboardPlacement.venue(i) == .pad)
        i.wanted = intent.open
        let venue = KeyboardPlacement.venue(i)
        let text = KeyboardPlacement.text(i, venue)
        if text != lastDecision {
            lastDecision = text
            ScreenLog.log("keyboard", "decision \(text) (\(why))")
        }
        let show = venue == .pad
        if padKeyboardOpen != show {
            padKeyboardOpen = show
            updateDim(why: "keyboard \(show ? "open" : "closed")")
        }
    }
}

/// What iPadOS does to the wheel, as learned. Kept across launches.
enum ScrollLearning {
    static let key = "screen.scrollLearnedReverse"

    static func load(_ d: UserDefaults = .standard) -> Bool? { d.object(forKey: key) == nil ? nil : d.bool(forKey: key) }
    static func save(_ v: Bool, _ d: UserDefaults = .standard) { d.set(v, forKey: key) }
}

extension Notification.Name {
    /// The host view controller asks UIKit again for the pointer lock and the home indicator.
    static let tuxScreenChanged = Notification.Name("tux.screen.changed")
}
