// SPDX-License-Identifier: GPL-2.0-or-later
import Foundation
import Combine
import Network
#if canImport(UIKit)
import UIKit
#endif

/// What the encoder and the sound tap give ScreenLink. Each closure runs on an engine thread.
struct ScreenLinkMedia {
    var format: (_ width: UInt32, _ height: UInt32, _ parameterSets: [Data]) -> Void
    var frame: (_ data: Data, _ keyframe: Bool, _ ptsNanos: UInt64) -> Void
    var audioFormat: (_ rate: UInt32, _ channels: UInt8) -> Void
    var audio: (Data) -> Void
    /// Asked before each frame: true means the encoder must make a key frame.
    var wantsKeyframe: () -> Bool
}

/// The engine calls ScreenLink makes. TuxScreenEngine is the real one. All calls come from the main thread.
@MainActor
protocol ScreenLinkEngine: AnyObject {
    func plug(_ on: Bool)
    func touch(slot: Int, phase: Int, x: Int, y: Int)
    func touchFrame()
    func touchCancel()
    func mouse(dx: Int, dy: Int, buttons: UInt, wheel: Int, pan: Int)
    func key(usage: UInt8, down: Bool)
    /// Makes the encoder and sets both sinks. A second call replaces the first.
    func startMedia(bitrate: UInt32, maxFPS: UInt32, output: ScreenLinkMedia)
    /// Clears both sinks first (no call after that), then destroys the encoder.
    func stopMedia()
    /// Frames and sound pass (true) or are dropped (false).
    func setSending(_ on: Bool)
    func requestKeyframe()
}

/// The iPad as the screen of the running machine. One per session, owned by SessionView. Main actor.
/// The decisions are in ScreenLinkPolicy. This class runs its commands against the network, the router and the engine.
@MainActor
final class ScreenLink: ObservableObject {
    static let bitrate: UInt32 = 20_000_000
    static let maxFPS: UInt32 = 60

    enum Tool: Equatable {
        /// An iPad has the picture: "Take the picture back".
        case takeBack
        /// The owner took it back: "Send the picture to the iPad".
        case send
    }

    @Published private(set) var tool: Tool?
    /// The name of the iPad that has the link.
    @Published private(set) var screenName: String?

    private struct Active {
        let connection: LinkConnection
        let peer: LinkPeer
        let generation: Int
    }

    private let peers: ScreenPeers
    private let engine: ScreenLinkEngine
    private let now: () -> TimeInterval
    private let advertise: Bool
    private var policy = ScreenLinkPolicy()
    private var display: DisplayRouter?
    private let targetID = UUID()
    private var listeners: [String: (listener: LinkListener, key: Data)] = [:]
    /// The port of each peer's listener. For tests, which dial it.
    private(set) var ports: [String: NWEndpoint.Port] = [:]
    private var knownPeers: [LinkPeer] = []
    private var active: Active?
    private var generation = 0
    private var pending: [(inout ScreenLinkPolicy) -> [ScreenLinkPolicy.Command]] = []
    private var running = false
    private var wake: Task<Void, Never>?
    private var cancellables = Set<AnyCancellable>()
    private var observers: [NSObjectProtocol] = []

    init(peers: ScreenPeers, engine: ScreenLinkEngine, advertise: Bool = true,
         now: @escaping () -> TimeInterval = { ProcessInfo.processInfo.systemUptime }) {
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
        display.$guestHidden
            .sink { [weak self] hidden in MainActor.assumeIsolated { self?.guestHidden(hidden) } }
            .store(in: &cancellables)
        peers.$peers
            .sink { [weak self] list in MainActor.assumeIsolated { self?.peersChanged(list) } }
            .store(in: &cancellables)
        #if canImport(UIKit)
        let center = NotificationCenter.default
        observers = [
            center.addObserver(forName: UIApplication.willResignActiveNotification, object: nil, queue: .main) { [weak self] _ in
                MainActor.assumeIsolated { self?.appActive(false) }
            },
            center.addObserver(forName: UIApplication.didBecomeActiveNotification, object: nil, queue: .main) { [weak self] _ in
                MainActor.assumeIsolated { self?.appActive(true) }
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

    func machine(running on: Bool) { dispatch { [now] p in p.machine(running: on, now: now()) } }
    func appActive(_ on: Bool) { dispatch { [now] p in p.appActive(on, now: now()) } }
    func guestHidden(_ hidden: Bool) { dispatch { [now] p in p.guestHidden(hidden, now: now()) } }

    /// The session ends: the link goes as if the machine stopped, and every listener stops.
    func end() {
        machine(running: false)
        for o in observers { NotificationCenter.default.removeObserver(o) }
        observers = []
        cancellables.removeAll()
        wake?.cancel()
        display?.remoteSink = nil
        display = nil
    }

    /// The toolbar item: take the picture back, or send it to the iPad again.
    func toggleTakeBack() {
        let take = tool == .takeBack
        dispatch { [now] p in p.takeBack(take, now: now()) }
    }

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
        // The router may have put a wired monitor in front of the iPad.
        if policy.phase == .active, let display, display.isRemote != policy.routed {
            let isRemote = display.isRemote
            pending.append { [now] p in p.routed(isRemote, now: now()) }
        }
        let t: Tool? = policy.hasPicture ? .takeBack
            : (policy.takenBack && policy.hasPeers && policy.machineRunning ? .send : nil)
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
            self?.dispatch { p in p.tick(now: clock()) }
        }
    }

    private func execute(_ c: ScreenLinkPolicy.Command) {
        switch c {
        case let .listen(on):
            if on { reconcileListeners() } else { stopListeners() }
        case let .addTarget(w, h):
            display?.connectRemote(targetID, pixels: CGSize(width: Int(w), height: Int(h)))
        case let .updateTarget(w, h):
            display?.updateRemote(targetID, pixels: CGSize(width: Int(w), height: Int(h)))
        case .removeTarget:
            display?.disconnect(targetID)
        case let .plug(on):
            engine.plug(on)
        case .startMedia:
            if let conn = active?.connection {
                engine.startMedia(bitrate: Self.bitrate, maxFPS: Self.maxFPS, output: Self.media(for: conn))
            }
        case .stopMedia:
            engine.stopMedia()
        case let .sending(on):
            engine.setSending(on)
        case .keyframe:
            engine.requestKeyframe()
        case let .send(m):
            active?.connection.send(m)
        case let .closeConnection(flush):
            guard let a = active else { break }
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

    private func run(_ i: ScreenLinkPolicy.Input) {
        switch i {
        case let .touch(slot, phase, x, y): engine.touch(slot: Int(slot), phase: Int(phase), x: Int(x), y: Int(y))
        case .touchFrame: engine.touchFrame()
        case .touchCancel: engine.touchCancel()
        case let .mouse(dx, dy, buttons, wheel, pan): engine.mouse(dx: Int(dx), dy: Int(dy), buttons: UInt(buttons), wheel: Int(wheel), pan: Int(pan))
        case let .key(usage, down): engine.key(usage: usage, down: down)
        }
    }

    /// The engine's threads talk to the connection directly: it queues, and drops what the policy of its queue says.
    private static func media(for conn: LinkConnection) -> ScreenLinkMedia {
        ScreenLinkMedia(
            format: { w, h, sets in conn.send(.videoFormat(width: w, height: h, parameterSets: sets)) },
            frame: { data, key, pts in conn.send(.videoFrame(ptsNanos: pts, keyframe: key, data: data)) },
            audioFormat: { rate, channels in conn.send(.audioFormat(rate: rate, channels: channels)) },
            audio: { conn.send(.audio($0)) },
            wantsKeyframe: { conn.takeNeedsKeyframe() })
    }

    // MARK: listeners: one for each paired iPad, advertised with `for`

    private func peersChanged(_ list: [LinkPeer]) {
        knownPeers = list
        dispatch { p in p.peers(count: list.count) }
        if policy.listening { reconcileListeners() }
        if let a = active, !list.contains(where: { $0.id == a.peer.id }) {
            dispatch { [now] p in p.closed(now: now()) } // forgotten while linked
        }
    }

    private func stopListeners() {
        for (_, l) in listeners { l.listener.stop() }
        listeners = [:]
        ports = [:]
    }

    /// A listener for each paired iPad with its current key. New and changed keys start at once; gone ones stop.
    private func reconcileListeners() {
        let wanted = Dictionary(uniqueKeysWithValues: knownPeers.compactMap { p in peers.key(for: p.id).map { (p.id, ($0, p)) } })
        for (id, l) in listeners where wanted[id]?.0 != l.key {
            l.listener.stop()
            listeners[id] = nil
            ports[id] = nil
        }
        for (id, (key, peer)) in wanted where listeners[id] == nil {
            let name = String("\(peers.deviceName) for \(peer.name)".prefix(60))
            let l = LinkListener(deviceID: peers.localDeviceID, name: name, mode: .link, psk: key, identity: id, forScreenID: id)
            l.onConnection = { [weak self] conn in
                DispatchQueue.main.async { MainActor.assumeIsolated { self?.incoming(conn, from: peer) } }
            }
            l.onReady = { [weak self] port in
                DispatchQueue.main.async { MainActor.assumeIsolated { self?.ports[id] = port } }
            }
            l.onFailed = { [weak self] why in
                NSLog("screen link listener: %@", why)
                DispatchQueue.main.async { MainActor.assumeIsolated { self?.listenerFailed(id) } }
            }
            do {
                try l.start(advertise: advertise)
                listeners[id] = (l, key)
            } catch {
                NSLog("screen link listener: %@", "\(error)")
            }
        }
    }

    private func listenerFailed(_ id: String) {
        guard let l = listeners[id] else { return }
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

    // MARK: connections

    private func incoming(_ conn: LinkConnection, from peer: LinkPeer) {
        guard !running, policy.incoming() else { conn.close(); return }
        generation += 1
        let gen = generation
        active = Active(connection: conn, peer: peer, generation: gen)
        conn.onState = { [weak self] s in
            DispatchQueue.main.async { MainActor.assumeIsolated { self?.connectionState(s, gen) } }
        }
        conn.onMessage = { [weak self] m in
            DispatchQueue.main.async { MainActor.assumeIsolated { self?.received(m, gen) } }
        }
        conn.start()
        settle()
    }

    private func connectionState(_ s: LinkConnectionState, _ gen: Int) {
        guard gen == active?.generation else { return }
        if case .closed = s { dispatch { [now] p in p.closed(now: now()) } }
    }

    private func received(_ m: LinkMessage, _ gen: Int) {
        guard gen == active?.generation else { return }
        switch m {
        case let .hello(version, width, height, _, hevc):
            dispatch { [now] p in p.hello(version: version, width: width, height: height, hevc: hevc, now: now()) }
        case let .touch(slot, phase, x, y):
            dispatch { p in p.input(.touch(slot: slot, phase: phase, x: x, y: y)) }
        case .touchFrame:
            dispatch { p in p.input(.touchFrame) }
        case .touchCancel:
            dispatch { p in p.input(.touchCancel) }
        case let .mouse(dx, dy, buttons, wheel, pan):
            dispatch { p in p.input(.mouse(dx: dx, dy: dy, buttons: buttons, wheel: wheel, pan: pan)) }
        case let .key(usage, down):
            dispatch { p in p.input(.key(usage: usage, down: down)) }
        case .needKeyframe:
            if policy.mediaOn { engine.requestKeyframe() }
        default:
            break
        }
    }
}

extension ScreenLink: RemoteSinkOwner {
    func remotePictureLeft() { dispatch { [now] p in p.routed(false, now: now()) } }
    func remotePictureBack() { dispatch { [now] p in p.routed(true, now: now()) } }
}
