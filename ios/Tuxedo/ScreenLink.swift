// SPDX-License-Identifier: GPL-2.0-or-later
import Foundation
import Combine
import Network
#if canImport(GameController)
import GameController
#endif
#if canImport(UIKit)
import UIKit
import AVFAudio
#endif

/// What the encoder and the sound tap give ScreenLink. Each closure runs on an engine thread.
struct ScreenLinkMedia {
    var format: (_ width: UInt32, _ height: UInt32, _ parameterSets: [Data]) -> Void
    var frame: (_ data: Data, _ keyframe: Bool, _ ptsNanos: UInt64) -> Void
    var audioFormat: (_ rate: UInt32, _ channels: UInt8, _ device: UInt8) -> Void
    var audio: (Data) -> Void
    var cursorImage: (_ serial: UInt32, _ width: UInt16, _ height: UInt16, _ hotX: UInt16, _ hotY: UInt16, _ bgra: Data) -> Void
    var cursorMove: (_ x: Int32, _ y: Int32, _ visible: Bool, _ serial: UInt32) -> Void
    /// Asked before each frame: true means the encoder must make a key frame.
    var wantsKeyframe: () -> Bool
    /// A video frame waits for the network. Cheap, any thread.
    var videoBusy: () -> Bool
    /// Called on the connection's queue when the last waiting video frame has left. nil clears it.
    var setOnFree: ((() -> Void)?) -> Void
}

/// What the media path counted, for the stats line. The delays cover the time since the last call.
struct ScreenLinkMediaStats {
    var sinkFrames: UInt64 = 0
    var submitted: UInt64 = 0
    var skipped: UInt64 = 0
    var replaced: UInt64 = 0
    var encoderOut: UInt64 = 0
    var keyFrames: UInt64 = 0
    var encoderDropped: UInt64 = 0
    var outBytes: UInt64 = 0
    var largestFrame = 0
    var hasStale = false
    var ackTimeouts: UInt64 = 0
    var encoderStalls: UInt64 = 0
    var acksWork = true
    var hardware = -1
    var lowLatency = -1
    /// The stream's colour: 1 is 4:2:2, 0 is 4:2:0, -1 before the first session.
    var chroma = -1
    var sinkToOutput = DelayStats()
    var ackDelay = DelayStats()
    /// `skipped` by reason (see VideoFlow).
    var skippedLink: UInt64 = 0
    var skippedWindow: UInt64 = 0
    var skippedEncoder: UInt64 = 0
    var cursorImages: UInt64 = 0
    var cursorMoves: UInt64 = 0
}

/// Remote calls that reached the engine, and calls the bridge refused because the machine did not run.
struct ScreenLinkRemoteCounts {
    var plug: UInt64 = 0, touch: UInt64 = 0, touchFrame: UInt64 = 0, touchCancel: UInt64 = 0, mouse: UInt64 = 0, refused: UInt64 = 0
}

/// The engine calls ScreenLink makes. TuxScreenEngine is the real one. Calls come from the main thread,
/// except the input calls: they are safe from any thread, and the connection's queue makes them.
@MainActor
protocol ScreenLinkEngine: AnyObject {
    func plug(_ on: Bool)
    nonisolated func touch(slot: Int, phase: Int, x: Int, y: Int)
    nonisolated func touchFrame()
    nonisolated func touchCancel()
    nonisolated func mouse(dx: Int, dy: Int, buttons: UInt, wheel: Int, pan: Int)
    nonisolated func key(usage: UInt8, down: Bool)
    /// Makes the encoder and sets both sinks. A second call replaces the first.
    func startMedia(bitrate: UInt32, maxFPS: UInt32, chroma: UInt8, output: ScreenLinkMedia)
    /// Clears both sinks first (no call after that), then destroys the encoder.
    func stopMedia()
    /// Frames and sound pass (true) or are dropped (false).
    func setSending(_ on: Bool)
    func requestKeyframe()
    /// Applies a new bitrate to the running encoder, if there is one.
    func setBitrate(_ bps: UInt32)
    /// Applies a colour mode (0 is 4:2:0, 1 is 4:2:2) to the running encoder, if there is one.
    func setChroma(_ mode: UInt8)
    /// The iPad handled the video frame with this pts and every one before it.
    func videoAck(pts: UInt64)
    func mediaStats() -> ScreenLinkMediaStats?
    func remoteCounts() -> ScreenLinkRemoteCounts?
    /// The guest's sound outputs: which exist, and where each plays. The engine plugs the cards, sets the routes, and puts a sink
    /// on each output that plays on the iPad while media runs.
    func applySound(_ plan: SoundPlan)
    /// What the guest's helper reported; nil with no machine.
    func soundView() -> SoundGuestView?
    /// Asks the guest to make this output its default; nil withdraws the wish.
    func wantSoundDefault(_ device: SoundDevice?)
    /// Called on the main actor after the helper's report changed what is known.
    var onSoundReport: (() -> Void)? { get set }
    /// Called on the main actor when the output that sounds on the phone changes (nil: none).
    var onSoundLocal: ((SoundDevice?) -> Void)? { get set }
}

/// What the guest told the phone about its sound outputs (see tux_vm_sound_view).
struct SoundGuestView: Equatable {
    /// Bit n: the phone plugged device n.
    var plugged: UInt8 = SoundDevice.iphone.bit
    /// Bit n: the guest lists a sink for device n.
    var guestHas: UInt8 = 0
    var current: SoundDevice?
    var helper = false
}

extension ScreenLinkEngine {
    func setBitrate(_ bps: UInt32) {}
    func setChroma(_ mode: UInt8) {}
    func videoAck(pts: UInt64) {}
    func mediaStats() -> ScreenLinkMediaStats? { nil }
    func remoteCounts() -> ScreenLinkRemoteCounts? { nil }
    func applySound(_ plan: SoundPlan) {}
    func soundView() -> SoundGuestView? { nil }
    func wantSoundDefault(_ device: SoundDevice?) {}
    var onSoundReport: (() -> Void)? { get { nil } set {} }
    var onSoundLocal: ((SoundDevice?) -> Void)? { get { nil } set {} }
}

/// Whether input may reach the engine, readable from the connection's queue. The main actor writes it.
final class InputGate {
    private let lock = NSLock()
    private var on = false
    var allowed: Bool {
        get { lock.lock(); defer { lock.unlock() }; return on }
        set { lock.lock(); on = newValue; lock.unlock() }
    }
}

/// Receive to engine call, for touches, from the connection's queue and from the main actor.
final class InputTimings {
    private let lock = NSLock()
    private var stats = DelayStats()
    private var fastCount = 0, slowCount = 0

    func add(_ delay: TimeInterval, fast: Bool) {
        lock.lock()
        stats.add(delay)
        if fast { fastCount += 1 } else { slowCount += 1 }
        lock.unlock()
    }

    /// The delays since the last call. The counts run on.
    func take() -> (stats: DelayStats, fast: Int, slow: Int) {
        lock.lock(); defer { lock.unlock() }
        let s = stats
        stats = DelayStats()
        return (s, fastCount, slowCount)
    }
}

/// The iPad as the screen of the running machine. One per session, owned by SessionView. Main actor.
/// The decisions are in ScreenLinkPolicy. This class runs its commands against the network, the router and the engine.
@MainActor
final class ScreenLink: ObservableObject {
    static let maxFPS: UInt32 = 60
    static let statsInterval: TimeInterval = 2

    enum Tool: Equatable {
        /// An iPad has the picture: "Take the picture back".
        case takeBack
        /// The owner took it back: "Send the picture to the iPad".
        case send
    }

    /// What the iPad said about its keyboard for this link. Back to the default when the link ends.
    struct PadKeyboard: Equatable {
        var linked = false
        var wish = KeyboardPlacement.Wish.phone
        var hideWithHardware = true
        var padHardware = false
    }

    @Published private(set) var tool: Tool?
    @Published private(set) var padKeyboard = PadKeyboard()
    /// A hardware keyboard on this phone, as the iPad was told.
    @Published private(set) var phoneHardware = false
    /// The name of the iPad that has the link.
    @Published private(set) var screenName: String?

    private struct Active {
        let connection: LinkConnection
        /// A Wi-Fi Aware link names its iPad when the iPad's identity message comes in.
        var peer: LinkPeer
        let generation: Int
    }

    private let peers: ScreenPeers
    private let engine: ScreenLinkEngine
    private let now: () -> TimeInterval
    private let advertise: Bool
    private var policy = ScreenLinkPolicy()
    private var transport: LinkTransportPolicy
    private var display: DisplayRouter?
    private let targetID = UUID()
    /// The fallback link: one Bonjour listener for each iPad that has a key.
    private struct Listening {
        let listener: LinkListener
        let key: Data
    }
    private var listeners: [String: Listening] = [:]
    private let awareListener = AwareListening()
    private var knownPeers: [LinkPeer] = []
    private var knownAware: [AwareDevice] = []
    private var pairedCount: Int { peers.aware.supported && transport.override != .network ? knownAware.count : knownPeers.count }
    /// The port of each peer's listener. For tests, which dial it.
    private(set) var ports: [String: NWEndpoint.Port] = [:]
    private var active: Active?
    private var generation = 0
    private var pending: [(inout ScreenLinkPolicy) -> [ScreenLinkPolicy.Command]] = []
    private var running = false
    private var wake: Task<Void, Never>?
    private var cancellables = Set<AnyCancellable>()
    private var observers: [NSObjectProtocol] = []
    /// Why the next close happens, for the log.
    private var cause = "unknown"
    private var nextKeyframeSource = "resume (un-hide, wake, or the router gave the picture back)"
    private var rx = Received()
    private let inputGate = InputGate()
    private let inputTimings = InputTimings()
    private var statsTask: Task<Void, Never>?
    private var statsAt: TimeInterval = 0
    private var statsVideoBytes: UInt64 = 0
    private var statsLoggedEncoder = false
    private var loggedChroma: [Int] = []
    private let hardwareKeyboard: () -> Bool
    private var phoneTextWanted = false
    private let setPhoneOutput: (PhoneOutput) -> String?
    /// What decides the guest's sound outputs, the plan made from it, what the guest reported, and the output that sounds on the phone.
    private var soundSituation = SoundSituation()
    private var soundPlan: SoundPlan?
    private var soundGuest = SoundGuestView()
    private var soundLocal: SoundDevice?
    private var phoneOutput: PhoneOutput?
    private var soundSent: [UInt8]?

    /// Messages from the iPad, counted for each connection.
    private struct Received {
        var touch = 0, touchFrame = 0, touchCancel = 0, mouse = 0, key = 0, ack = 0, needKey = 0
        /// Input messages the policy dropped.
        var gated = 0
        var gateLogged = false
    }

    /// Makes the phone's audio session send sound to the system's choice, or to the built-in speaker. Returns an error text.
    /// iOS accepts `overrideOutputAudioPort` only in the playAndRecord category, so the speaker moves the app there and the
    /// system's choice moves it back to playback (the category TuxApp sets).
    nonisolated static func applyPhoneOutput(_ output: PhoneOutput) -> String? {
        #if canImport(UIKit)
        let session = AVAudioSession.sharedInstance()
        do {
            if output == .builtInSpeaker {
                if session.category != .playAndRecord {
                    try session.setCategory(.playAndRecord, mode: .default, options: [.mixWithOthers, .defaultToSpeaker])
                }
                try session.overrideOutputAudioPort(.speaker)
            } else if session.category == .playAndRecord {
                try session.overrideOutputAudioPort(.none)
                try session.setCategory(.playback, mode: .default, options: [.mixWithOthers])
            }
            return nil
        } catch {
            return "\(error)"
        }
        #else
        return nil
        #endif
    }

    /// A hardware keyboard is attached to this device.
    nonisolated static func keyboardAttached() -> Bool {
        #if canImport(GameController)
        return GCKeyboard.coalesced != nil
        #else
        return false
        #endif
    }

    init(peers: ScreenPeers, engine: ScreenLinkEngine, advertise: Bool = true, transport: LinkTransportOverride = .current,
         hardwareKeyboard: @escaping () -> Bool = ScreenLink.keyboardAttached,
         setPhoneOutput: @escaping (PhoneOutput) -> String? = ScreenLink.applyPhoneOutput,
         now: @escaping () -> TimeInterval = { ProcessInfo.processInfo.systemUptime }) {
        self.setPhoneOutput = setPhoneOutput
        self.hardwareKeyboard = hardwareKeyboard
        phoneHardware = hardwareKeyboard()
        self.transport = LinkTransportPolicy(role: .publisher, override: transport)
        self.peers = peers
        self.engine = engine
        self.advertise = advertise
        self.now = now
    }

    // MARK: the session's hooks

    /// Once, when the session appears: follows the router and the paired iPads.
    func attach(display: DisplayRouter) {
        guard self.display == nil else { return }
        self.display = display
        display.remoteSink = self
        awareListener.onConnection = { [weak self] conn in
            DispatchQueue.main.async { MainActor.assumeIsolated { self?.incoming(conn, from: LinkPeer(id: "aware", name: "iPad")) } }
        }
        awareListener.onEvent = { text in LinkLog.log("aware \(text)") }
        awareListener.onFailed = { [weak self] why in
            LinkLog.log("aware listener FAILED error=\(why)")
            DispatchQueue.main.async { MainActor.assumeIsolated { self?.awareListenerFailed() } }
        }
        display.$guestHidden
            .sink { [weak self] hidden in MainActor.assumeIsolated { self?.guestHidden(hidden) } }
            .store(in: &cancellables)
        display.$hasPhoneDisplay
            .sink { [weak self] on in MainActor.assumeIsolated { self?.phoneDisplayChanged(on) } }
            .store(in: &cancellables)
        engine.onSoundReport = { [weak self] in self?.soundReported() }
        engine.onSoundLocal = { [weak self] dev in self?.soundLocalChanged(dev) }
        soundReported()
        // Paired devices and fallback keys both change what can link. `peersChanged` reads them again.
        Publishers.CombineLatest(peers.$peers, peers.$awareDevices)
            .sink { [weak self] list, devices in MainActor.assumeIsolated { self?.peersChanged(list, devices) } }
            .store(in: &cancellables)
        let center = NotificationCenter.default
        #if canImport(UIKit)
        observers = [
            center.addObserver(forName: UIApplication.willResignActiveNotification, object: nil, queue: .main) { [weak self] _ in
                MainActor.assumeIsolated { self?.appActive(false) }
            },
            center.addObserver(forName: UIApplication.didBecomeActiveNotification, object: nil, queue: .main) { [weak self] _ in
                MainActor.assumeIsolated { self?.appActive(true) }
            },
        ]
        #endif
        #if canImport(GameController)
        observers += [
            center.addObserver(forName: .GCKeyboardDidConnect, object: nil, queue: .main) { [weak self] _ in
                MainActor.assumeIsolated { self?.hardwareChanged() }
            },
            center.addObserver(forName: .GCKeyboardDidDisconnect, object: nil, queue: .main) { [weak self] _ in
                MainActor.assumeIsolated { self?.hardwareChanged() }
            },
        ]
        #endif
    }

    /// tux_vm_state: 1 running, 2 stopped or 0 not started, 3 changing (nothing to do).
    func machineState(_ state: Int32) {
        switch state {
        case 1: machine(running: true)
        case 0, 2: machine(running: false)
        default: break
        }
    }

    func machine(running on: Bool) {
        LinkLog.log("machine running=\(on)")
        if !on { cause = "machine stopped" }
        dispatch { [now] p in p.machine(running: on, now: now()) }
    }
    func appActive(_ on: Bool) {
        LinkLog.log("app active=\(on)")
        dispatch { [now] p in p.appActive(on, now: now()) }
    }
    func guestHidden(_ hidden: Bool) {
        LinkLog.log("guest hidden=\(hidden)")
        if !hidden { nextKeyframeSource = "un-hide" }
        dispatch { [now] p in p.guestHidden(hidden, now: now()) }
    }

    /// The session ends: the link goes as if the machine stopped, and every listener stops.
    func end() {
        cause = "the session ended"
        machine(running: false)
        for o in observers { NotificationCenter.default.removeObserver(o) }
        observers = []
        cancellables.removeAll()
        wake?.cancel()
        statsTask?.cancel()
        statsTask = nil
        display?.remoteSink = nil
        display = nil
        engine.onSoundReport = nil
        engine.onSoundLocal = nil
    }

    /// The toolbar item: take the picture back, or send it to the iPad again.
    func toggleTakeBack() {
        let take = tool == .takeBack
        LinkLog.log("toolbar: \(take ? "take the picture back" : "send the picture to the iPad")")
        if take { cause = "picture taken back by the owner" }
        dispatch { [now] p in p.takeBack(take, now: now()) }
    }

    /// How many inputs took the fast path and the slow one. For tests.
    func inputTimingsForTests() -> (fast: Int, slow: Int) { let t = inputTimings.take(); return (t.fast, t.slow) }

    /// The counters of the linked connection. For tests.
    func activeStats() -> LinkConnectionStats? { active?.connection.statsSnapshot() }

    var toolLabel: String { tool == .send ? "Send the picture to the iPad" : "Take the picture back" }
    var toolSymbol: String { tool == .send ? "ipad.and.arrow.forward" : "ipad.landscape" }

    // MARK: running commands

    /// One event at a time. An event raised by a command (the router answering) waits for the batch to end.
    private func dispatch(_ event: @escaping (inout ScreenLinkPolicy) -> [ScreenLinkPolicy.Command]) {
        pending.append(event)
        guard !running else { return }
        running = true
        while !pending.isEmpty {
            let next = pending.removeFirst()
            for c in next(&policy) { execute(c) }
            settle()
        }
        running = false
    }

    private func settle() {
        let t: Tool? = policy.hasPicture ? .takeBack
            : (policy.takenBack && policy.hasPeers && policy.machineRunning ? .send : nil)
        if inputGate.allowed != policy.acceptsInput { inputGate.allowed = policy.acceptsInput }
        if tool != t { tool = t }
        let name = policy.phase == .active ? active?.peer.name : nil
        if screenName != name { screenName = name }
        scheduleWake()
    }

    private func scheduleWake() {
        wake?.cancel()
        wake = nil
        guard let at = policy.nextWake else { return }
        let clock = now
        wake = Task { [weak self] in
            let wait = at - clock()
            if wait > 0 { try? await Task.sleep(nanoseconds: UInt64(wait * 1e9) + 1_000_000) }
            guard !Task.isCancelled else { return }
            self?.cause = "timer (the phone was inactive too long)"
            self?.dispatch { p in p.tick(now: clock()) }
        }
    }

    private func execute(_ c: ScreenLinkPolicy.Command) {
        switch c {
        case let .listen(on):
            LinkLog.log("listen \(on ? "on" : "off") (paired iPads: \(pairedCount))")
            if on { reconcileListeners() } else { stopListeners() }
        case let .addTarget(w, h, scale):
            LinkLog.log("remote target add \(w)x\(h) scale=\(scale == 0 ? "auto" : "\(scale)")")
            nextKeyframeSource = "connect"
            guard let display else { break }
            display.connectRemote(targetID, pixels: CGSize(width: Int(w), height: Int(h)), scale: scale == 0 ? nil : Double(scale))
            // A wired monitor may already be in front of the iPad: the router did not call back.
            if !display.isRemote { pending.append { [now] p in p.routed(false, now: now()) } }
        case let .updateTarget(w, h, scale):
            LinkLog.log("remote target update \(w)x\(h) scale=\(scale == 0 ? "auto" : "\(scale)") (second hello)")
            nextKeyframeSource = "size or scale change"
            display?.updateRemote(targetID, pixels: CGSize(width: Int(w), height: Int(h)), scale: scale == 0 ? nil : Double(scale))
        case .removeTarget:
            LinkLog.log("remote target remove")
            display?.disconnect(targetID)
        case let .plug(on):
            LinkLog.log("plug \(on ? "on" : "off") (call made now)")
            engine.plug(on)
            soundSituation.padLinked = on
            if !on { soundSituation.padDisplay = false; soundSent = nil }
            soundSituationChanged("iPad \(on ? "linked" : "unlinked")")
        case .startMedia:
            LinkLog.log("media start bitrate=\(policy.bitrate) maxFPS=\(Self.maxFPS) chroma wish=\(policy.chroma)")
            if let conn = active?.connection {
                engine.startMedia(bitrate: policy.bitrate, maxFPS: Self.maxFPS, chroma: policy.chroma, output: Self.media(for: conn))
            }
        case let .setBitrate(bps):
            LinkLog.log("bitrate set \(bps) source=ipad")
            engine.setBitrate(bps)
        case let .setChroma(mode):
            LinkLog.log("chroma wish=\(mode) source=ipad")
            engine.setChroma(mode)
        case .stopMedia:
            LinkLog.log("media stop")
            engine.stopMedia()
        case let .sending(on):
            LinkLog.log("sending \(on ? "on" : "off")")
            engine.setSending(on)
        case .keyframe:
            LinkLog.log("keyframe requested source=\(nextKeyframeSource)")
            nextKeyframeSource = "resume (un-hide, wake, or the router gave the picture back)"
            engine.requestKeyframe()
        case let .send(m):
            if case let .state(st) = m { LinkLog.log("state sent \(st)") }
            active?.connection.send(m)
        case let .closeConnection(flush):
            guard let a = active else { break }
            LinkLog.log("close peer=\(a.peer.name) flush=\(flush) cause=\(cause)")
            cause = "unknown"
            stopStats()
            resetPadKeyboard()
            active = nil
            generation += 1
            a.connection.onMessage = nil
            a.connection.onState = nil
            if flush {
                Task { try? await Task.sleep(nanoseconds: 200_000_000); a.connection.close() }
            } else {
                a.connection.close()
            }
        case let .input(i):
            run(i)
        }
    }

    private func run(_ i: ScreenLinkPolicy.Input) { Self.run(i, on: engine) }

    /// The engine's threads talk to the connection directly: it queues, and drops what the policy of its queue says.
    private static func media(for conn: LinkConnection) -> ScreenLinkMedia {
        ScreenLinkMedia(
            format: { w, h, sets in
                LinkLog.log("videoFormat sent \(w)x\(h) parameterSets=\(sets.count)")
                conn.send(.videoFormat(width: w, height: h, parameterSets: sets))
            },
            frame: { data, key, pts in conn.send(.videoFrame(ptsNanos: pts, keyframe: key, data: data)) },
            audioFormat: { rate, channels, device in conn.send(.audioFormat(rate: rate, channels: channels, device: device)) },
            audio: { conn.send(.audio($0)) },
            cursorImage: { serial, w, h, hx, hy, px in conn.send(.cursorImage(serial: serial, width: w, height: h, hotX: hx, hotY: hy, bgra: px)) },
            cursorMove: { x, y, visible, serial in conn.send(.cursorMove(x: x, y: y, visible: visible, serial: serial)) },
            wantsKeyframe: { conn.takeNeedsKeyframe() },
            videoBusy: { conn.isVideoBusy },
            setOnFree: { conn.setOnVideoFree($0) })
    }

    // MARK: listeners: Wi-Fi Aware first, then one Bonjour listener for each iPad with a key (the fallback)

    /// The publishers fire before the properties change: the new lists come as arguments.
    private func peersChanged(_ list: [LinkPeer], _ devices: [AwareDevice]) {
        knownPeers = list
        knownAware = devices
        let count = pairedCount
        dispatch { p in p.peers(count: count) }
        if policy.listening { reconcileListeners() }
        guard let a = active else { return }
        if a.connection.transport == .network, !list.contains(where: { $0.id == a.peer.id }) {
            cause = "the iPad was forgotten while linked"
            dispatch { [now] p in p.closed(now: now()) }
        } else if a.connection.transport == .aware, peers.aware.supported, devices.isEmpty {
            cause = "the pairing was removed while linked"
            dispatch { [now] p in p.closed(now: now()) }
        }
    }

    private func stopListeners() {
        if !listeners.isEmpty || awareListener.isRunning {
            LinkLog.log("listeners stopped (aware=\(awareListener.isRunning) network=\(listeners.count))")
        }
        // The accepted link runs in the listener's task, so a stop during a link can end it. Hidden `link.aware.stopListener` tries it.
        if active == nil || UserDefaults.standard.bool(forKey: "link.aware.stopListener") { awareListener.stop() }
        for (_, l) in listeners { l.listener.stop() }
        listeners = [:]
        ports = [:]
        transport.stop()
    }

    /// Wi-Fi Aware listens when the policy says so. The fallback listeners for each iPad with its current key start at once,
    /// since a screen decides when to use them. New and changed keys restart; gone ones stop.
    private func reconcileListeners() {
        transport.aware(supported: peers.aware.supported, paired: knownAware.count)
        if transport.waitingSince == nil {
            transport.begin(now: now())
            LinkLog.log("listen \(transport.text)")
        }
        if transport.wantsAware {
            if !awareListener.isRunning {
                LinkLog.log("aware listener start")
                awareListener.start()
            }
        } else if awareListener.isRunning {
            LinkLog.log("aware listener stop")
            awareListener.stop()
        }
        let wantNetwork = transport.wantsNetwork(now: now(), endpointAvailable: true)
        let wanted: [String: (Data, LinkPeer)] = wantNetwork
            ? Dictionary(uniqueKeysWithValues: knownPeers.compactMap { p in peers.key(for: p.id).map { (p.id, ($0, p)) } }) : [:]
        for (id, l) in listeners where wanted[id]?.0 != l.key {
            LinkLog.log("listener stopped for=\(id.prefix(8)) (key changed, iPad forgotten or network link not wanted)")
            l.listener.stop()
            listeners[id] = nil
            ports[id] = nil
        }
        for (id, (key, peer)) in wanted where listeners[id] == nil {
            if let l = startListener(id: id, key: key, peer: peer) { listeners[id] = Listening(listener: l, key: key) }
        }
        LinkLog.log("listeners reconciled aware=\(awareListener.isRunning) network=\(listeners.count) \(transport.text)")
    }

    private func startListener(id: String, key: Data, peer: LinkPeer) -> LinkListener? {
        let name = String("\(peers.deviceName) for \(peer.name)".prefix(60))
        let l = LinkListener(deviceID: peers.localDeviceID, name: name, psk: key, identity: id, forScreenID: id)
        l.onConnection = { [weak self] conn in
            DispatchQueue.main.async { MainActor.assumeIsolated { self?.incoming(conn, from: peer) } }
        }
        l.onReady = { [weak self] port in
            LinkLog.log("listener started for=\(id.prefix(8)) transport=network name=\(name) port=\(port)")
            DispatchQueue.main.async { MainActor.assumeIsolated { self?.ports[id] = port } }
        }
        l.onFailed = { [weak self] why in
            NSLog("screen link listener: %@", why)
            LinkLog.log("listener FAILED for=\(id.prefix(8)) transport=network error=\(why)")
            DispatchQueue.main.async { MainActor.assumeIsolated { self?.listenerFailed(id) } }
        }
        do {
            try l.start(advertise: advertise)
            return l
        } catch {
            NSLog("screen link listener: %@", "\(error)")
            LinkLog.log("listener start threw for=\(id.prefix(8)) transport=network error=\(error)")
            return nil
        }
    }

    private func listenerFailed(_ id: String) {
        guard let l = listeners[id] else { return }
        LinkLog.log("listener restart in 2 s for=\(id.prefix(8))")
        l.listener.stop()
        listeners[id] = nil
        ports[id] = nil
        // Try again after a pause while the machine runs.
        Task { [weak self] in
            try? await Task.sleep(nanoseconds: 2_000_000_000)
            guard let self, self.policy.listening else { return }
            self.reconcileListeners()
        }
    }

    private func awareListenerFailed() {
        awareListener.stop()
        LinkLog.log("aware listener restart in 5 s")
        Task { [weak self] in
            try? await Task.sleep(nanoseconds: 5_000_000_000)
            guard let self, self.policy.listening else { return }
            self.reconcileListeners()
        }
    }

    // MARK: connections

    /// A connection came in on any link. Not private: a test hands one over.
    func incoming(_ conn: LinkConnection, from peer: LinkPeer) {
        if running {
            LinkLog.log("connection REFUSED peer=\(peer.name): the policy was busy")
            conn.close()
            return
        }
        let why = policy.refusalReason
        guard policy.incoming() else {
            LinkLog.log("connection REFUSED peer=\(peer.name): \(why ?? "policy said no")")
            conn.close()
            return
        }
        LinkLog.log("connection accepted peer=\(peer.name) transport=\(conn.transport.rawValue)")
        generation += 1
        let gen = generation
        active = Active(connection: conn, peer: peer, generation: gen)
        rx = Received()
        startStats(conn)
        conn.onState = { [weak self] s in
            DispatchQueue.main.async { MainActor.assumeIsolated { self?.connectionState(s, gen) } }
        }
        conn.onPath = { info, initial in
            LinkLog.log("path \(initial ? "at ready" : "changed") peer=\(peer.name) transport=\(conn.transport.rawValue) \(info.text)")
        }
        conn.onMetrics = { text in LinkLog.log("link \(text)", async: true) }
        // Input goes to the engine here, on the connection's queue, when the gate is open. The main actor only tracks it.
        let gate = inputGate, timings = inputTimings, engine = self.engine
        conn.onMessage = { [weak self] m in
            let at = LinkConnection.clock()
            var fast = false
            if let i = ScreenLinkPolicy.Input(m), gate.allowed {
                Self.run(i, on: engine)
                timings.add(LinkConnection.clock() - at, fast: true)
                fast = true
            }
            DispatchQueue.main.async { MainActor.assumeIsolated { self?.received(m, gen, fast: fast, at: at) } }
        }
        conn.start()
        // One iPad at a time: no listener while linked, and the radio rests.
        for c in policy.listenCommands() { execute(c) }
        transport.connected(conn.transport)
        LinkLog.log("link start \(transport.text)")
        settle()
    }

    private func connectionState(_ s: LinkConnectionState, _ gen: Int) {
        guard gen == active?.generation else { return }
        switch s {
        case .connecting:
            break
        case .ready:
            LinkLog.log("link ready peer=\(active?.peer.name ?? "?") transport=\(active?.connection.transport.rawValue ?? "?")")
        case let .closed(reason):
            LinkLog.log("connection closed peer=\(active?.peer.name ?? "?") reason=\(reason ?? "closed by this side")")
            cause = "connection ended (\(reason ?? "closed"))"
            transport.ended(now: now())
            dispatch { [now] p in p.closed(now: now()) }
        }
    }

    private func received(_ m: LinkMessage, _ gen: Int, fast: Bool = false, at: TimeInterval = 0) {
        guard gen == active?.generation else { return }
        switch m {
        case let .hello(version, width, height, scale, hevc):
            LinkLog.log("hello version=\(version) size=\(width)x\(height) scale=\(scale) hevc=\(hevc)")
            cause = "hello refused (version \(version), hevc \(hevc), size \(width)x\(height))"
            dispatch { [now] p in p.hello(version: version, width: width, height: height, scale: scale, hevc: hevc, now: now()) }
            if policy.phase == .active {
                sendKeyboardState("hello")
                soundSent = nil
                sendSoundDevices("hello")
            }
        case let .touch(slot, phase, x, y):
            rx.touch += 1
            noteInput("touch", rx.touch, "slot=\(slot) phase=\(phase) x=\(x) y=\(y)")
            input(.touch(slot: slot, phase: phase, x: x, y: y), fast: fast, at: at)
        case .touchFrame:
            rx.touchFrame += 1
            noteGate()
            input(.touchFrame, fast: fast, at: at)
        case .touchCancel:
            rx.touchCancel += 1
            noteGate()
            input(.touchCancel, fast: fast, at: at)
        case let .mouse(dx, dy, buttons, wheel, pan):
            rx.mouse += 1
            noteInput("mouse", rx.mouse, "dx=\(dx) dy=\(dy) buttons=\(buttons) wheel=\(wheel) pan=\(pan)")
            input(.mouse(dx: dx, dy: dy, buttons: buttons, wheel: wheel, pan: pan), fast: fast, at: at)
        case let .key(usage, down):
            rx.key += 1
            noteInput("key", rx.key, "usage=\(usage) down=\(down)")
            input(.key(usage: usage, down: down), fast: fast, at: at)
        case .peerIdentity:
            // Only a Wi-Fi Aware link carries keys: the system encrypts it.
            guard let a = active, a.connection.transport == .aware, let answer = peers.answerIdentity(m) else { break }
            LinkLog.log("fallback key \(answer.madeKey ? "made" : "kept") for iPad \(answer.peer.name) id=\(answer.peer.id.prefix(8)) sent over aware")
            active?.peer = answer.peer
            a.connection.send(answer.reply)
            settle()
        case let .videoBitrate(bps):
            dispatch { p in p.videoBitrate(bps) }
        case let .videoChroma(mode):
            dispatch { p in p.videoChroma(mode) }
        case let .keyboardPrefs(wish, hide, hardware):
            let next = PadKeyboard(linked: true, wish: .init(wire: wish), hideWithHardware: hide, padHardware: hardware)
            if next != padKeyboard {
                LinkLog.log("keyboard prefs from the iPad wish=\(next.wish == .pad ? "ipad" : "iphone") hide=\(hide) padHardware=\(hardware)")
                padKeyboard = next
            }
        case let .soundDefault(device):
            padChoseSound(device)
        case let .displayAttached(on):
            guard soundSituation.padDisplay != on else { break }
            LinkLog.log("sound: the iPad says a display is \(on ? "connected to it" : "gone")")
            soundSituation.padDisplay = on
            soundSituationChanged("iPad display \(on ? "connected" : "gone")")
        case .needKeyframe:
            rx.needKey += 1
            LinkLog.log("keyframe requested source=ipad mediaOn=\(policy.mediaOn)")
            if policy.mediaOn { engine.requestKeyframe() }
        case let .videoAck(pts):
            rx.ack += 1
            engine.videoAck(pts: pts)
        default:
            break
        }
    }

    /// The engine call was made already when `fast`. Then the policy only tracks it, and a call that came
    /// too late (the gate closed in between) is undone at once.
    private func input(_ i: ScreenLinkPolicy.Input, fast: Bool, at: TimeInterval) {
        if !fast {
            dispatch { p in p.input(i) }
            if at > 0, policy.acceptsInput { inputTimings.add(LinkConnection.clock() - at, fast: false) }
            return
        }
        guard !policy.track(i) else { return }
        switch i {
        case .touch(_, let phase, _, _) where phase != 2: engine.touchCancel()
        case .key(let usage, true): engine.key(usage: usage, down: false)
        case .mouse(_, _, let b, _, _) where b != 0: engine.mouse(dx: 0, dy: 0, buttons: 0, wheel: 0, pan: 0)
        default: break
        }
    }

    nonisolated private static func run(_ i: ScreenLinkPolicy.Input, on engine: ScreenLinkEngine) {
        switch i {
        case let .touch(slot, phase, x, y): engine.touch(slot: Int(slot), phase: Int(phase), x: Int(x), y: Int(y))
        case .touchFrame: engine.touchFrame()
        case .touchCancel: engine.touchCancel()
        case let .mouse(dx, dy, buttons, wheel, pan): engine.mouse(dx: Int(dx), dy: Int(dy), buttons: UInt(buttons), wheel: Int(wheel), pan: Int(pan))
        case let .key(usage, down): engine.key(usage: usage, down: down)
        }
    }

    /// Counts an input message the policy will drop, and logs the first 12 of a kind.
    private func noteInput(_ kind: String, _ n: Int, _ detail: String) {
        if n <= 12 { LinkLog.log("rx \(kind) #\(n) \(detail) accepted=\(policy.acceptsInput)") }
        noteGate()
    }

    private func noteGate() {
        guard let why = policy.inputGateReason else { return }
        rx.gated += 1
        if !rx.gateLogged {
            rx.gateLogged = true
            LinkLog.log("input gate CLOSED: \(why); input from the iPad is dropped")
        }
    }

    // MARK: keyboard

    private func resetPadKeyboard() {
        guard padKeyboard != PadKeyboard() else { return }
        LinkLog.log("keyboard prefs reset: the link ended")
        padKeyboard = PadKeyboard()
    }

    /// The guest wants text (from tux-keyboard). The session reports it as it changes.
    func setTextWanted(_ wanted: Bool) {
        guard wanted != phoneTextWanted else { return }
        phoneTextWanted = wanted
        if policy.phase == .active { sendKeyboardState("text wanted \(wanted)") }
    }

    private func hardwareChanged() {
        let now = hardwareKeyboard()
        guard now != phoneHardware else { return }
        phoneHardware = now
        LinkLog.log("hardware keyboard on the phone: \(now)")
        if policy.phase == .active { sendKeyboardState("hardware keyboard") }
    }

    private func sendKeyboardState(_ why: String) {
        guard let c = active?.connection else { return }
        LinkLog.log("keyboard state sent hardware=\(phoneHardware) textWanted=\(phoneTextWanted) (\(why))")
        c.send(.keyboardState(hardware: phoneHardware, textWanted: phoneTextWanted))
    }

    // MARK: sound outputs

    /// The plan follows the situation: plug the cards, set the routes, and tell the iPad.
    private func soundSituationChanged(_ why: String) {
        let plan = SoundRoutePolicy.plan(soundSituation)
        if plan != soundPlan {
            soundPlan = plan
            let names = SoundDevice.allCases.filter { plan.has($0) }.map { "\($0.id)->\(Self.name(plan.destination(of: $0)))" }
            LinkLog.log("sound: \(why): outputs \(names.joined(separator: " "))\(soundSituation.helper ? "" : " (the guest has no sound helper)")")
            engine.applySound(plan)
        }
        updatePhoneOutput()
        sendSoundDevices(why)
    }

    private static func name(_ d: SoundDestination) -> String {
        switch d {
        case .phone: return "phone"
        case .padLink: return "iPad"
        case .silent: return "silent"
        }
    }

    private func phoneDisplayChanged(_ on: Bool) {
        guard soundSituation.phoneDisplay != on else { return }
        LinkLog.log("sound: a display is \(on ? "connected to" : "gone from") the iPhone")
        soundSituation.phoneDisplay = on
        soundSituationChanged("iPhone display \(on ? "connected" : "gone")")
    }

    /// The guest's helper reported, or a machine started: read what it says.
    private func soundReported() {
        guard let v = engine.soundView() else { return }
        let first = soundPlan == nil
        if v != soundGuest {
            LinkLog.log("sound: the guest lists \(SoundDevice.devices(in: v.guestHas).map(\.id).joined(separator: ",")), default \(v.current?.id ?? "none"), helper \(v.helper)")
            soundGuest = v
        }
        if soundSituation.helper != v.helper {
            soundSituation.helper = v.helper
            soundSituationChanged(v.helper ? "the guest's sound helper reported" : "no sound helper in this machine")
        } else if first {
            soundSituationChanged("session start")
        } else {
            sendSoundDevices("the guest reported")
        }
    }

    private func soundLocalChanged(_ dev: SoundDevice?) {
        guard dev != soundLocal else { return }
        soundLocal = dev
        updatePhoneOutput()
    }

    /// One audio route for the app: "iPhone" with a display connected forces the speaker, and every other case takes the system's.
    private func updatePhoneOutput() {
        let out = SoundRoutePolicy.phoneOutput(local: soundLocal, phoneDisplay: soundSituation.phoneDisplay)
        guard out != phoneOutput else { return }
        if let why = setPhoneOutput(out) {
            LinkLog.log("sound: phone output \(out) FAILED (\(why)); the sound stays on the system's route")
            return
        }
        phoneOutput = out
        LinkLog.log("sound: phone output \(out == .builtInSpeaker ? "built-in speaker" : "the system's choice") (sounding \(soundLocal?.id ?? "nothing"), display \(soundSituation.phoneDisplay))")
    }

    private func padChoseSound(_ wire: UInt8) {
        guard let dev = SoundDevice(wire: wire), let plan = soundPlan, plan.has(dev) else {
            LinkLog.log("sound: the iPad chose output \(wire), which does not exist; ignored")
            return
        }
        guard soundGuest.helper else {
            LinkLog.log("sound: the iPad chose \(dev.id), but the guest has no sound helper; nothing done")
            return
        }
        LinkLog.log("sound: the iPad chose \(dev.id) as the default output")
        engine.wantSoundDefault(dev)
    }

    /// The outputs the guest lists and its default, for the iPad's "Play sound on". Sent when they change, and at the link's start.
    private func sendSoundDevices(_ why: String) {
        guard policy.phase == .active, let c = active?.connection else { return }
        let devices = soundGuest.helper ? soundGuest.guestHas : (soundPlan?.present ?? SoundDevice.iphone.bit)
        let state = [devices, soundGuest.current.map { UInt8($0.rawValue) } ?? LinkMessage.soundNone, soundGuest.helper ? 1 : 0]
        guard state != soundSent else { return }
        soundSent = state
        LinkLog.log("sound: devices sent to the iPad: \(SoundDevice.devices(in: devices).map(\.id).joined(separator: ",")), default \(soundGuest.current?.id ?? "none"), helper \(soundGuest.helper) (\(why))")
        c.send(.soundDevices(devices: state[0], current: state[1], helper: soundGuest.helper))
    }

    // MARK: stats

    private func startStats(_ conn: LinkConnection) {
        statsTask?.cancel()
        statsAt = now()
        statsVideoBytes = 0
        statsLoggedEncoder = false
        loggedChroma = []
        _ = conn.statsSnapshot(resetWindow: true)
        statsTask = Task { [weak self] in
            while !Task.isCancelled {
                try? await Task.sleep(nanoseconds: UInt64(Self.statsInterval * 1e9))
                guard !Task.isCancelled else { return }
                self?.logStats()
            }
        }
    }

    private func stopStats() {
        if active != nil { logStats() }
        statsTask?.cancel()
        statsTask = nil
    }

    private func logStats() {
        guard let a = active else { return }
        let t = now()
        let dt = max(t - statsAt, 0.001)
        let origin = LinkConnection.clock() - dt // window start on the connection's clock
        statsAt = t
        let c = a.connection.statsSnapshot(resetWindow: true)
        let mbit = Double(c.videoBytes &- statsVideoBytes) * 8 / dt / 1e6
        statsVideoBytes = c.videoBytes
        var line = String(format: "stats %.1fs", dt)
        if let m = engine.mediaStats() {
            line += " | sink=\(m.sinkFrames) submitted=\(m.submitted) skipped=\(m.skipped) (link=\(m.skippedLink) window=\(m.skippedWindow) encoder=\(m.skippedEncoder)) replaced=\(m.replaced) stale=\(m.hasStale ? 1 : 0)"
            line += " | cursor img=\(m.cursorImages) move=\(m.cursorMoves)"
            line += " | enc out=\(m.encoderOut) key=\(m.keyFrames) drop=\(m.encoderDropped) stalls=\(m.encoderStalls)"
            line += " | sent frames=\(c.videoFrames) qdrop=\(c.queueDrops) qkey=\(c.queueKeyRequests)"
            line += String(format: " video=%.2fMbit/s largest=%dKB audio=%dB", mbit, max(m.largestFrame, c.largestVideo) / 1024, Int(c.audioBytes))
            line += " | delay sink>enc=\(m.sinkToOutput.text) enc>write=\(c.writeDelay.text) send>ack=\(m.ackDelay.text) ackTimeouts=\(m.ackTimeouts) acks=\(m.acksWork ? "ok" : "OFF")"
            line += " | hist send>ack[\(m.ackDelay.histogramText)] rtt[\(c.rtt.histogramText)] enc>write[\(c.writeDelay.histogramText)]"
            line += " | over100ms@ms send>ack=\(m.ackDelay.spikeText(since: origin)) rtt=\(c.rtt.spikeText(since: origin)) enc>write=\(c.writeDelay.spikeText(since: origin))"
            if m.hardware >= 0, !statsLoggedEncoder {
                statsLoggedEncoder = true
                LinkLog.log("encoder session hardware=\(m.hardware) lowLatency=\(m.lowLatency) bitrate=\(policy.bitrate)")
            }
            if loggedChroma != [Int(policy.chroma), m.chroma] {
                loggedChroma = [Int(policy.chroma), m.chroma]
                LinkLog.log("chroma wish=\(policy.chroma) in use=\(m.chroma) hardware=\(m.hardware) lowLatency=\(m.lowLatency)")
            }
            line += " | chroma wish=\(policy.chroma) in use=\(m.chroma)"
        } else {
            line += " | no media"
        }
        line += String(format: " | target=%.1fMbit/s", Double(policy.bitrate) / 1e6)
        line += " | rtt=\(c.rtt.text)"
        let rxe = inputTimings.take()
        line += " | rx>engine=\(rxe.stats.text) fast=\(rxe.fast) slow=\(rxe.slow) hist[\(rxe.stats.histogramText)]"
        line += " | rx touch=\(rx.touch) frame=\(rx.touchFrame) cancel=\(rx.touchCancel) mouse=\(rx.mouse) key=\(rx.key) ack=\(rx.ack) gated=\(rx.gated)"
        if let r = engine.remoteCounts() {
            line += " | engine plug=\(r.plug) touch=\(r.touch) frame=\(r.touchFrame) cancel=\(r.touchCancel) mouse=\(r.mouse) refused=\(r.refused)"
        }
        line += " | transport=\(a.connection.transport.rawValue)"
        LinkLog.log(line, async: true)
    }
}

extension ScreenLink: RemoteSinkOwner {
    func remotePictureLeft() { dispatch { [now] p in p.routed(false, now: now()) } }
    func remotePictureBack() { dispatch { [now] p in p.routed(true, now: now()) } }
}
