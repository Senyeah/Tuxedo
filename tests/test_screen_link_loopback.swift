// SPDX-License-Identifier: GPL-2.0-or-later
import Foundation
import Network
import QuartzCore

// The phone's pairing and link logic against a fake iPad that uses ios/Link and the iPad's PairingSession as the
// iPad app does. Loopback TCP with no Bonjour. The engine is a fake, so no encoder, no sink and no guest.

/// Everything that crosses into the engine, in order: engine calls and the router's layer calls.
nonisolated(unsafe) private var storedEvents: [String] = []
private let eventsLock = NSLock()
/// Input calls come from the connection's queue, so the list has a lock.
var events: [String] {
    get { eventsLock.lock(); defer { eventsLock.unlock() }; return storedEvents }
    set { eventsLock.lock(); storedEvents = newValue; eventsLock.unlock() }
}
func record(_ e: String) { eventsLock.lock(); storedEvents.append(e); eventsLock.unlock() }

@_cdecl("tux_vm_set_display_layer")
func recordDisplayLayer(_ layer: UnsafeMutableRawPointer?) { record(layer == nil ? "layer nil" : "layer set") }

@MainActor
final class FakeEngine: ScreenLinkEngine {
    var output: ScreenLinkMedia?
    var sending = false
    var keyframes = 0
    var onAck: ((UInt64) -> Void)?

    func plug(_ on: Bool) { record("plug \(on)") }
    nonisolated func touch(slot: Int, phase: Int, x: Int, y: Int) { record("touch \(slot) \(phase) \(x) \(y)") }
    nonisolated func touchFrame() { record("touchFrame") }
    nonisolated func touchCancel() { record("touchCancel") }
    nonisolated func mouse(dx: Int, dy: Int, buttons: UInt, wheel: Int, pan: Int) { record("mouse \(dx) \(dy) \(buttons) \(wheel) \(pan)") }
    nonisolated func key(usage: UInt8, down: Bool) { record("key \(usage) \(down)") }
    func startMedia(bitrate: UInt32, maxFPS: UInt32, output: ScreenLinkMedia) {
        record("startMedia \(bitrate) \(maxFPS)")
        self.output = output
    }
    func stopMedia() { record("stopMedia"); output = nil; sending = false }
    func setSending(_ on: Bool) { sending = on; record("sending \(on)") }
    func requestKeyframe() { keyframes += 1; record("keyframe") }
    func setBitrate(_ bps: UInt32) { record("setBitrate \(bps)") }
    func videoAck(pts: UInt64) { onAck?(pts) }
}

/// What TuxScreenEngine does with each presented frame, with the same VideoFlow and the same connection calls.
/// The encoder is instant. Frames are numbered: the pts of frame n is n + 1.
final class SimEncoder {
    let out: ScreenLinkMedia
    let flow = Box(VideoFlow<Int>())
    let keyRequests = Box(0)
    let payload: Data

    init(out: ScreenLinkMedia, frameBytes: Int) {
        self.out = out
        payload = Data(repeating: 7, count: frameBytes)
        out.setOnFree { [weak self] in self?.pump() }
    }

    /// The sink: one presented frame.
    func present(_ n: Int) {
        let busy = out.videoBusy()
        flow.with { f in
            let r = f.offer(n, linkBusy: busy, encoderDropped: 0, now: LinkConnection.clock())
            if let s = r.submit { encode(&f, s) }
        }
    }

    func ack(_ pts: UInt64) {
        flow.with { _ = $0.ack(pts: pts, now: LinkConnection.clock()) }
        pump()
    }

    func pump() {
        flow.with { f in
            if let s = f.takeStale(linkBusy: out.videoBusy(), encoderDropped: 0, now: LinkConnection.clock()) { encode(&f, s) }
        }
    }

    private func encode(_ f: inout VideoFlow<Int>, _ n: Int) {
        if out.wantsKeyframe() { keyRequests.with { $0 += 1 } }
        out.frame(payload, n == 0, UInt64(n + 1))
        f.encoderOutput(pts: UInt64(n + 1), now: LinkConnection.clock())
    }
}

final class Box<T> {
    private let lock = NSLock()
    private var v: T
    init(_ v: T) { self.v = v }
    func with<R>(_ f: (inout T) -> R) -> R { lock.lock(); defer { lock.unlock() }; return f(&v) }
}

/// The fake iPad's link connection, as TuxScreen's ScreenModel makes it.
final class FakeScreen {
    let connection: LinkConnection
    let received = Box<[LinkMessage]>([])
    let states = Box<[LinkConnectionState]>([])

    init(port: NWEndpoint.Port, key: Data, identity: String) {
        connection = LinkConnection(endpoint: .hostPort(host: "127.0.0.1", port: port), parameters: LinkParameters.make(psk: key, identity: identity))
        connection.onMessage = { [received] m in
            if case .ping = m { return }
            received.with { $0.append(m) }
        }
        connection.onState = { [states, connection] s in
            states.with { $0.append(s) }
            if s == .ready { connection.send(.hello(version: LinkMessage.protocolVersion, width: 2266, height: 1488, scale: 2, hevc: true)) }
        }
        connection.start()
    }

    var isReady: Bool { states.with { $0.contains(.ready) } }
    var isClosed: Bool { states.with { $0.contains { if case .closed = $0 { return true }; return false } } }
    func has(_ m: LinkMessage) -> Bool { received.with { $0.contains(m) } }
    func index(of m: LinkMessage) -> Int? { received.with { $0.firstIndex(of: m) } }
}

@main
struct ScreenLinkLoopbackTests {
    static func check(_ c: Bool, _ m: String) { if !c { fatalError(m) } }

    @MainActor static func wait(_ what: String, _ timeout: TimeInterval = 8, _ cond: () -> Bool) {
        let end = Date().addingTimeInterval(timeout)
        while Date() < end {
            if cond() { return }
            RunLoop.current.run(until: Date().addingTimeInterval(0.02))
        }
        check(cond(), "timed out: \(what)")
    }

    @MainActor static func settle(_ s: TimeInterval = 0.3) {
        RunLoop.current.run(until: Date().addingTimeInterval(s))
    }

    @MainActor static func main() {
        pairingFlow()
        let (peers, screenStore) = pairing()
        link(peers: peers, screenStore: screenStore)
        print("screen link loopback: ok")
    }

    // MARK: the pure pairing flow: the verdict waits for the code and the identity

    static func pairingFlow() {
        var phone = PhonePairingFlow()
        var screen = PairingMachine(role: .screen)
        var toPhone = screen.start().send.reduce(Data(), +)
        var toScreen = phone.start().send.reduce(Data(), +)
        // Key exchange only: both sides have the code, the phone has no identity yet.
        var step = phone.receive(toPhone)
        toScreen += step.send.reduce(Data(), +)
        let s = screen.receive(toScreen)
        check(s.code != nil, "screen has the code")
        toPhone = s.send.reduce(Data(), +)
        step = phone.receive(toPhone)
        check(step.shown == nil && step.failed == nil, "no identity yet: nothing to show")
        check(phone.decide(accept: true) == nil, "no verdict before the identity")
        step = phone.receive(PairingIdentityFrame.frame(deviceID: "S-1", name: "  Hall iPad "))
        check(step.shown?.code == s.code && step.shown?.screen == PairingIdentity(deviceID: "S-1", name: "Hall iPad"), "code and identity shown")
        let d = phone.decide(accept: true)
        check(d?.send == Data([3, 0]) && d?.save?.peerID == "S-1" && d?.save?.key == s.key, "accept: verdict 03 00 and the key under the screen's ID")
        check(phone.decide(accept: false) == nil, "one decision only")
        // Identity before the key exchange ends is as good: order does not matter.
        var p2 = PhonePairingFlow()
        var m2 = PairingMachine(role: .screen)
        var early = p2.receive(PairingIdentityFrame.frame(deviceID: "S-2", name: "x"))
        check(early.shown == nil, "identity alone shows nothing")
        let a = p2.start().send.reduce(Data(), +)
        let screenReveal = m2.receive(a).send.reduce(Data(), +)
        let r = p2.receive(m2.start().send.reduce(Data(), +))
        _ = m2.receive(r.send.reduce(Data(), +))
        early = p2.receive(screenReveal)
        check(early.shown?.screen.deviceID == "S-2", "shown once both are there")
        check(p2.decide(accept: false) == PhonePairingFlow.Decision(send: Data([4, 0]), save: nil), "reject: 04 00 and nothing saved")
        // A bad identity fails the run.
        var p3 = PhonePairingFlow()
        check(p3.receive(Data([5, 3]) + Data("abc".utf8)).failed != nil, "bad identity fails")
    }

    // MARK: pairing over TCP, with the iPad's own PairingSession

    @MainActor static func pairing() -> (ScreenPeers, InMemoryLinkKeyStore) {
        let phoneStore = InMemoryLinkKeyStore(), screenStore = InMemoryLinkKeyStore()
        let peers = ScreenPeers(store: phoneStore, deviceName: "Test iPhone", advertise: false, wifi: LinkWiFiMonitor(fixed: true))
        let screenID = screenStore.localDeviceID()

        func run(accept: Bool) -> PairingVerdict {
            peers.startPairing()
            wait("pairing listener") { peers.pairingPort != nil }
            let session = PairingSession(endpoint: .hostPort(host: "127.0.0.1", port: peers.pairingPort!), deviceID: screenID, name: "Test iPad")
            let code = Box<String?>(nil), key = Box<Data?>(nil), verdict = Box<PairingVerdict?>(nil)
            session.onCode = { c, k in code.with { $0 = c }; key.with { $0 = k } }
            session.onVerdict = { v in verdict.with { $0 = v } }
            session.onFailed = { why in fatalError("screen pairing failed: \(why)") }
            session.start()
            wait("phone shows the code") { if case .code = peers.pairing { return true }; return false }
            guard case let .code(shown, name) = peers.pairing else { fatalError() }
            check(shown == code.with { $0 }, "both sides show the same code")
            check(name == "Test iPad", "the phone shows the iPad's name")
            check(peers.peers.isEmpty || !accept, "nothing stored before the owner decides")
            peers.decide(accept: accept)
            wait("screen gets the verdict") { verdict.with { $0 } != nil }
            let v = verdict.with { $0 }!
            if v == .accepted { screenStore.save(key: key.with { $0 }!, peerID: "phone", peerName: "Test iPhone") }
            wait("phone is idle") { peers.pairing == .idle }
            return v
        }

        check(run(accept: false) == .rejected, "rejected reaches the screen")
        check(peers.peers.isEmpty && phoneStore.key(peerID: screenID) == nil, "a rejected run stores nothing")
        check(run(accept: true) == .accepted, "accepted reaches the screen")
        check(peers.peers == [LinkPeer(id: screenID, name: "Test iPad")], "the phone lists the iPad under its device ID and name")
        check(phoneStore.key(peerID: screenID) == screenStore.key(peerID: "phone"), "both sides hold the same key")

        // Cancel before the iPad comes: the listener stops.
        peers.startPairing()
        wait("listener") { peers.pairingPort != nil }
        peers.cancelPairing()
        check(peers.pairing == .idle && peers.pairingPort == nil, "cancel stops the listener")
        return (peers, screenStore)
    }

    // MARK: a link that cannot keep up: the iPad stops reading and acking

    @MainActor static func congestion(link: ScreenLink, engine: FakeEngine, ipad: FakeScreen) {
        let sim = SimEncoder(out: engine.output!, frameBytes: 128 * 1024)
        engine.onAck = { sim.ack($0) }
        let got = Box<[UInt64]>([]) // the pts of each video frame the iPad received
        let conn = ipad.connection
        conn.onMessage = { [received = ipad.received] m in
            switch m {
            case let .videoFrame(pts, _, _):
                got.with { $0.append(pts) }
                conn.send(.videoAck(ptsNanos: pts))
            case .ping, .audio: break
            default: received.with { $0.append(m) }
            }
        }
        settle(0.3)
        let before = link.activeStats()!
        let keyBefore = engine.keyframes

        // The ack window: with no acks coming, only about two frames go out, whatever the presenter offers.
        conn.setReceivePaused(true)
        var n = 1000
        let stall = Date().addingTimeInterval(2.5)
        while Date() < stall {
            sim.present(n)
            n += 1
            RunLoop.current.run(until: Date().addingTimeInterval(0.004))
        }
        let newest = n - 1
        let offered = n - 1000
        let skipped = sim.flow.with { $0.skipped }, submitted = sim.flow.with { $0.submitted }
        check(skipped > offered / 2, "most frames were skipped while the iPad did not ack: \(skipped) of \(offered)")
        check(submitted <= 12, "only a few frames went out without acks (the 1 s ack timeout lets two through each second): \(submitted)")
        check(sim.flow.with { $0.stale } == newest, "the newest frame is the stale one")
        let during = link.activeStats()!
        check(during.queueDrops == before.queueDrops, "the link queue dropped nothing while stalled")
        check(during.queueKeyRequests == before.queueKeyRequests && sim.keyRequests.with { $0 } == 0, "no key frame was requested because of congestion")

        conn.setReceivePaused(false)
        wait("the newest frame arrives once the iPad acks", 20) { got.with { $0.last } == UInt64(newest + 1) }
        settle(0.3)
        let pts = got.with { $0 }
        check(pts == pts.sorted() && Set(pts).count == pts.count, "frames arrive in order, none twice")
        check(pts.last == UInt64(newest + 1), "the newest frame is the one sent when the link frees")
        let submittedAll = Int(sim.flow.with { $0.submitted })
        check(pts.count == submittedAll, "every submitted frame arrived, no skipped frame did: \(pts.count) of \(submittedAll)")
        let after = link.activeStats()!
        check(after.queueDrops == before.queueDrops, "the queue dropped no frame at all")
        check(after.queueKeyRequests == before.queueKeyRequests && sim.keyRequests.with { $0 } == 0 && engine.keyframes == keyBefore, "no key frame because of congestion")
        check(!sim.out.videoBusy() && sim.flow.with { $0.stale == nil }, "nothing waits at the end")
        engine.onAck = nil

        // The connection's own flag: with the receiver stopped and big frames, the socket fills, the flag stays up, and the
        // free callback comes once the receiver reads again. These frames are key frames, so no chain breaks.
        let freed = Box(0)
        sim.out.setOnFree { freed.with { $0 += 1 } }
        let big = Data(repeating: 3, count: 1024 * 1024)
        conn.setReceivePaused(true)
        settle(0.1)
        var frame = 5000, busyFor = 0
        let fill = Date().addingTimeInterval(20)
        while busyFor < 40, Date() < fill {
            sim.out.frame(big, true, UInt64(frame))
            frame += 1
            RunLoop.current.run(until: Date().addingTimeInterval(0.005))
            busyFor = sim.out.videoBusy() ? busyFor + 1 : 0
        }
        check(busyFor >= 40, "a full socket keeps the video-busy flag up (\(frame - 5000) frames of 1 MB)")
        let freedBefore = freed.with { $0 }
        conn.setReceivePaused(false)
        wait("the busy flag drops once the receiver reads", 20) { !sim.out.videoBusy() }
        check(freed.with { $0 } > freedBefore, "the free callback ran")
        wait("the last big frame arrives", 20) { got.with { $0.last } == UInt64(frame - 1) }
        sim.out.setOnFree(nil)
    }

    // MARK: the link

    @MainActor static func link(peers: ScreenPeers, screenStore: InMemoryLinkKeyStore) {
        let screenID = screenStore.localDeviceID()
        let key = screenStore.key(peerID: "phone")!
        var firstPort: NWEndpoint.Port!
        let engine = FakeEngine()
        let display = DisplayRouter()
        let link = ScreenLink(peers: peers, engine: engine, advertise: false, wifi: LinkWiFiMonitor(fixed: true))
        let phoneLayer = CAMetalLayer(), monitorLayer = CAMetalLayer()
        display.connect(UUID(), layer: phoneLayer, role: .device)
        link.attach(display: display)

        check(link.ports.isEmpty, "no listener before the machine runs")
        link.machineState(1)
        wait("listener for the paired iPad") { link.ports[screenID] != nil }

        // A key for another identity does not get in.
        let stranger = FakeScreen(port: link.ports[screenID]!, key: Data(repeating: 9, count: 32), identity: screenID)
        wait("wrong key fails") { stranger.isClosed }
        check(!stranger.isReady, "wrong key is never ready")
        check(!events.contains("plug true"), "nothing plugged for a stranger")

        // Connect.
        events = []
        firstPort = link.ports[screenID]!
        let ipad = FakeScreen(port: link.ports[screenID]!, key: key, identity: screenID)
        wait("iPad gets running") { ipad.has(.state(.running)) }
        check(display.isRemote && display.isExternal && display.externalPixels == CGSize(width: 2266, height: 1488), "router has the remote target with the iPad's pixels")
        check(link.tool == .takeBack && link.screenName == "Test iPad", "tool and name")
        let order = events.filter { $0.hasPrefix("plug") || $0.hasPrefix("startMedia") || $0 == "layer nil" || $0 == "keyframe" }
        check(order == ["layer nil", "plug true", "startMedia 12000000 60", "keyframe"], "connect order: \(order)")
        check(engine.sending, "frames pass")

        // No listener while linked, and the accepted connection outlives the listener that took it.
        check(link.ports.isEmpty, "no listener while a link is up")
        let second = FakeScreen(port: firstPort, key: key, identity: screenID)
        wait("a second dial finds nobody") { second.isClosed }
        check(!second.isReady && !ipad.isClosed && ipad.isReady, "the first stays, the second never gets ready")

        // The iPad asks for a bitrate: it reaches the encoder at once and is used when the encoder is made again.
        events = []
        ipad.connection.send(.videoBitrate(bps: 20_000_000))
        wait("bitrate set") { events.contains("setBitrate 20000000") }
        ipad.connection.send(.videoBitrate(bps: 999_000_000))
        wait("bitrate clamped") { events.contains("setBitrate 60000000") }
        ipad.connection.send(.videoBitrate(bps: 20_000_000))
        wait("bitrate back") { events.filter { $0 == "setBitrate 20000000" }.count == 2 }

        // Encoder output reaches the iPad, in order. A key frame request from the iPad reaches the encoder.
        let out = engine.output!
        DispatchQueue.global().sync {
            out.format(2264, 1488, [Data([1]), Data([2]), Data([3])])
            out.frame(Data([0, 0, 0, 1, 9]), true, 1000)
            out.audioFormat(48000, 2)
            out.audio(Data(repeating: 1, count: 1920))
        }
        wait("video and sound arrive") { ipad.has(.audio(Data(repeating: 1, count: 1920))) }
        let f = ipad.index(of: .videoFormat(width: 2264, height: 1488, parameterSets: [Data([1]), Data([2]), Data([3])]))
        let k = ipad.index(of: .videoFrame(ptsNanos: 1000, keyframe: true, data: Data([0, 0, 0, 1, 9])))
        check(f != nil && k != nil && f! < k!, "format before the key frame")
        check(ipad.has(.audioFormat(rate: 48000, channels: 2)), "audio format")
        let before = engine.keyframes
        ipad.connection.send(.needKeyframe)
        wait("needKeyframe reaches the encoder") { engine.keyframes == before + 1 }

        congestion(link: link, engine: engine, ipad: ipad)

        // Input reaches the engine, and is released when the guest is hidden.
        events = []
        ipad.connection.send(.touch(slot: 1, phase: 0, x: 100, y: 200))
        ipad.connection.send(.touchFrame)
        ipad.connection.send(.mouse(dx: 3, dy: -4, buttons: 1, wheel: 120, pan: 0))
        ipad.connection.send(.key(usage: 4, down: true))
        wait("input arrives") { events.contains("key 4 true") }
        check(events == ["touch 1 0 100 200", "touchFrame", "mouse 3 -4 1 120 0", "key 4 true"], "input in order: \(events)")
        check(link.inputTimingsForTests().fast >= 4, "input took the fast path (the connection's queue calls the engine)")
        events = []
        display.guestHidden = true
        wait("hidden is sent") { ipad.has(.state(.hidden)) }
        check(events == ["sending false", "key 4 false", "mouse 0 0 0 0 0", "touchCancel"], "hidden releases input: \(events)")
        events = []
        ipad.connection.send(.key(usage: 5, down: true))
        settle()
        check(events.isEmpty, "input dropped while hidden")
        // Count before the change: the state message can arrive before the next line runs.
        let runs = ipad.received.with { $0.filter { $0 == .state(.running) }.count }
        display.guestHidden = false
        wait("running again") { engine.sending && ipad.received.with { $0.filter { $0 == .state(.running) }.count } == runs + 1 }
        check(events.suffix(2) == ["sending true", "keyframe"], "unhide: frames pass and a key frame: \(events)")

        // A wired monitor takes the picture: the sink goes before the layer, the iPad is paused, and it returns.
        events = []
        let monitorID = UUID()
        display.connect(monitorID, layer: monitorLayer, role: .external, screenPixels: CGSize(width: 1920, height: 1080))
        check(events.firstIndex(of: "stopMedia") != nil && events.firstIndex(of: "layer set") != nil
              && events.firstIndex(of: "stopMedia")! < events.firstIndex(of: "layer set")!, "sinks cleared before the layer is set: \(events)")
        wait("iPad paused") { ipad.has(.state(.paused)) }
        check(!display.isRemote && display.externalPixels == CGSize(width: 1920, height: 1080), "the wired monitor's pixels win")
        check(link.tool == nil && link.screenName == "Test iPad", "no take-back tool while a wire has the picture")
        check(engine.output == nil, "no encoder while a wire has the picture")
        events = []
        let pausedCount = ipad.received.with { $0.filter { $0 == .state(.running) }.count }
        display.disconnect(monitorID)
        wait("iPad running again") { ipad.received.with { $0.filter { $0 == .state(.running) }.count } == pausedCount + 1 }
        check(display.isRemote && link.tool == .takeBack, "the iPad has the picture again")
        check(events.contains("startMedia 20000000 60") && events.last == "keyframe", "media again with the iPad's bitrate, and a key frame: \(events)")

        // Take the picture back: the link closes, and nothing connects until it is sent again.
        events = []
        let tTake = Date()
        link.toggleTakeBack()
        wait("iPad link closed") { ipad.isClosed }
        check(link.tool == .send && link.ports.isEmpty, "send tool, no listener")
        check(events.contains("plug false") && events.contains("stopMedia"), "unplugged and media stopped: \(events)")
        let plugIndex = events.firstIndex(of: "plug false")!, stopIndex = events.firstIndex(of: "stopMedia")!
        check(plugIndex < stopIndex, "unplug before the sinks are cleared")
        check(!display.isRemote, "remote target gone")
        link.toggleTakeBack()
        wait("listener again") { link.ports[screenID] != nil }

        // Reconnect after the 500 ms rule: the plug waits at least 500 ms after the unplug.
        events = []
        let again = FakeScreen(port: link.ports[screenID]!, key: key, identity: screenID)
        wait("replug") { events.contains("plug true") }
        check(Date().timeIntervalSince(tTake) >= 0.5 && again.isReady, "plug came at least 500 ms after the unplug")
        check(events.contains("startMedia 12000000 60"), "a new link starts at the default bitrate: \(events)")
        check(link.ports.isEmpty, "no listener while the new link is up")

        // Pairing a waiting listener stops when a link starts is covered below. A new peer paired while linked gets no listener yet.
        peers.store.save(key: Data(repeating: 7, count: 32), peerID: "second-screen", peerName: "Second iPad")
        peers.reload()
        settle(0.4)
        check(link.ports.isEmpty, "no listener for the new peer while linked")

        // Forgetting the iPad that is linked ends the link. The listener for the other peer starts.
        peers.forget(LinkPeer(id: screenID, name: "Test iPad"))
        wait("link ends on forget") { again.isClosed }
        wait("listener for the second iPad") { link.ports["second-screen"] != nil }
        check(link.ports[screenID] == nil, "none for the forgotten iPad")

        // Machine stop: stopped goes to the iPad before the link closes. Its listeners stop.
        peers.store.save(key: key, peerID: screenID, peerName: "Test iPad")
        peers.reload()
        wait("listener back") { link.ports[screenID] != nil }
        // A pairing listener that waits stops when a link starts.
        peers.startPairing()
        wait("pairing listener") { peers.pairingPort != nil }
        let last = FakeScreen(port: link.ports[screenID]!, key: key, identity: screenID)
        wait("linked") { last.has(.state(.running)) }
        wait("the pairing listener stopped") { peers.pairingPort == nil }
        if case .failed = peers.pairing {} else { check(false, "pairing says why it stopped: \(peers.pairing)") }
        peers.cancelPairing()
        link.machineState(2)
        wait("stopped arrives") { last.has(.state(.stopped)) }
        wait("closed") { last.isClosed }
        check(link.ports.isEmpty, "listeners stop with the machine")
        link.end()
    }
}
