// SPDX-License-Identifier: GPL-2.0-or-later
import Foundation
import Network
import QuartzCore
import GameController

// The phone's link logic against a fake iPad that uses ios/Link as the iPad app does, on the network (fallback) link.
// Loopback TCP with no Bonjour. The engine is a fake, so no encoder, no sink and no guest.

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
    func startMedia(bitrate: UInt32, maxFPS: UInt32, chroma: UInt8, output: ScreenLinkMedia) {
        record("startMedia \(bitrate) \(maxFPS)" + (chroma != 0 ? " chroma \(chroma)" : ""))
        self.output = output
    }
    func stopMedia() { record("stopMedia"); output = nil; sending = false }
    func setSending(_ on: Bool) { sending = on; record("sending \(on)") }
    func requestKeyframe() { keyframes += 1; record("keyframe") }
    func setBitrate(_ bps: UInt32) { record("setBitrate \(bps)") }
    func setChroma(_ mode: UInt8) { record("setChroma \(mode)") }
    func videoAck(pts: UInt64) { onAck?(pts) }

    // The guest's sound outputs.
    var soundPlans: [SoundPlan] = []
    var guest = SoundGuestView()
    func applySound(_ plan: SoundPlan) { soundPlans.append(plan); record("applySound \(plan.present)") }
    func soundView() -> SoundGuestView? { guest }
    func wantSoundDefault(_ device: SoundDevice?) { record("want \(device?.id ?? "none")") }
    var onSoundReport: (() -> Void)?
    var onSoundLocal: ((SoundDevice?) -> Void)?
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

/// One end of an in-memory pipe, standing in for a Wi-Fi Aware stream on the Mac.
final class PipeStream: LinkByteStream {
    let kind: LinkTransportKind
    var onState: ((LinkStreamState) -> Void)?
    var onPath: ((LinkPathInfo) -> Void)?
    var onMetrics: ((String) -> Void)?
    var pathText: String? { "pipe" }
    weak var peer: PipeStream?
    private let lock = NSLock()
    private var inbox = Data()
    private var waiting: ((Data?, Bool, Error?) -> Void)?
    private var maxLength = 0
    private var ended = false
    private var queue: DispatchQueue?

    init(kind: LinkTransportKind) { self.kind = kind }

    func start(queue: DispatchQueue) {
        self.queue = queue
        queue.async { self.onState?(.ready) }
    }

    func send(_ data: Data, completion: @escaping (Error?) -> Void) {
        peer?.deliver(data)
        queue?.async { completion(nil) }
    }

    func receive(maximumLength: Int, completion: @escaping (Data?, Bool, Error?) -> Void) {
        lock.lock(); waiting = completion; maxLength = maximumLength; lock.unlock()
        flush()
    }

    func cancel() { peer?.finishInput() }

    private func deliver(_ d: Data) { lock.lock(); inbox.append(d); lock.unlock(); flush() }
    private func finishInput() { lock.lock(); ended = true; lock.unlock(); flush() }

    private func flush() {
        lock.lock()
        guard let w = waiting, let q = queue else { lock.unlock(); return }
        if !inbox.isEmpty {
            let n = min(inbox.count, maxLength)
            let out = Data(inbox.prefix(n))
            inbox = Data(inbox.dropFirst(n))
            waiting = nil
            lock.unlock()
            q.async { w(out, false, nil) }
        } else if ended {
            waiting = nil
            lock.unlock()
            q.async { w(nil, true, nil) }
        } else { lock.unlock() }
    }
}

/// The fake iPad's end of a pipe, and the phone's end to hand to ScreenLink.
final class FakePipeScreen {
    let phoneEnd: LinkConnection
    let connection: LinkConnection
    let received = Box<[LinkMessage]>([])
    let states = Box<[LinkConnectionState]>([])

    init(kind: LinkTransportKind) {
        let a = PipeStream(kind: kind), b = PipeStream(kind: kind)
        a.peer = b; b.peer = a
        phoneEnd = LinkConnection(stream: a)
        connection = LinkConnection(stream: b)
        connection.onMessage = { [received] m in
            if case .ping = m { return }
            received.with { $0.append(m) }
        }
        connection.onState = { [states] s in states.with { $0.append(s) } }
    }

    var isClosed: Bool { states.with { $0.contains { if case .closed = $0 { return true }; return false } } }
    func has(_ m: LinkMessage) -> Bool { received.with { $0.contains(m) } }
    var fallbackKeys: [LinkMessage] { received.with { $0.filter { if case .fallbackKey = $0 { return true }; return false } } }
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
        let phoneStore = InMemoryLinkKeyStore(), screenStore = InMemoryLinkKeyStore()
        let key = LinkKeyExchange.randomKey()
        phoneStore.save(key: key, peerID: screenStore.localDeviceID(), peerName: "Test iPad")
        screenStore.save(key: key, peerID: "phone", peerName: "Test iPhone")
        let peers = ScreenPeers(store: phoneStore, deviceName: "Test iPhone", advertise: false)
        link(peers: peers, screenStore: screenStore)
        print("screen link loopback: ok")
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
        let hardware = Box(false)
        let outputs = Box([PhoneOutput]())
        let outputFails = Box(0)
        let link = ScreenLink(peers: peers, engine: engine, advertise: false, transport: .network, hardwareKeyboard: { hardware.with { $0 } },
                              setPhoneOutput: { o in
                                  if outputFails.with({ n -> Bool in if n > 0 { n -= 1; return true }; return false }) { return "denied" }
                                  outputs.with { $0.append(o) }
                                  return nil
                              })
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

        // The first Wi-Fi Aware link (a pipe stands in for it): the iPad names itself, the phone answers with the fallback key.
        // A network link never carries keys, even when the iPad asks.
        do {
            let net = FakePipeScreen(kind: .network)
            link.incoming(net.phoneEnd, from: LinkPeer(id: "net-ipad", name: "Network iPad"))
            net.connection.start()
            net.connection.send(.peerIdentity(deviceID: "net-ipad", name: "Network iPad"))
            net.connection.send(.hello(version: LinkMessage.protocolVersion, width: 2266, height: 1488, scale: 2, hevc: true))
            wait("network pipe linked") { net.has(.state(.running)) }
            settle(0.3)
            check(net.fallbackKeys.isEmpty && peers.store.key(peerID: "net-ipad") == nil, "no key goes over a network link")
            net.connection.close()
            wait("network pipe closed") { link.ports[screenID] != nil }
            events = []

            let aware = FakePipeScreen(kind: .aware)
            link.incoming(aware.phoneEnd, from: LinkPeer(id: "aware", name: "iPad"))
            aware.connection.start()
            aware.connection.send(.peerIdentity(deviceID: "pipe-ipad", name: "Pipe iPad"))
            aware.connection.send(.hello(version: LinkMessage.protocolVersion, width: 2266, height: 1488, scale: 2, hevc: true))
            wait("aware pipe linked") { aware.has(.state(.running)) && aware.fallbackKeys.count == 1 }
            guard case let .fallbackKey(phoneID, _, keyA)? = aware.fallbackKeys.first else { fatalError("fallback key") }
            check(phoneID == peers.localDeviceID && peers.store.key(peerID: "pipe-ipad") == keyA && keyA.count == 32, "the phone made a key and kept it under the iPad's ID")
            wait("the link names the iPad") { link.screenName == "Pipe iPad" }
            check(link.ports.isEmpty, "no listener while the aware link is up")
            aware.connection.close()
            wait("aware pipe closed") { link.ports[screenID] != nil }
            // The next Wi-Fi Aware link gets the same key.
            let again = FakePipeScreen(kind: .aware)
            link.incoming(again.phoneEnd, from: LinkPeer(id: "aware", name: "iPad"))
            again.connection.start()
            again.connection.send(.peerIdentity(deviceID: "pipe-ipad", name: "Pipe iPad"))
            wait("same key again") { again.fallbackKeys.count == 1 }
            check(again.fallbackKeys.first == aware.fallbackKeys.first, "the same key is sent again")
            again.connection.close()
            wait("listener back") { link.ports[screenID] != nil }
            peers.forget(LinkPeer(id: "pipe-ipad", name: "Pipe iPad"))
            settle(0.8) // the next plug waits 500 ms after the last unplug
        }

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
        check(display.externalScale == 2, "the hello's scale reaches the router")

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
            out.audioFormat(48000, 2, 1)
            out.audio(Data(repeating: 1, count: 1920))
        }
        wait("video and sound arrive") { ipad.has(.audio(Data(repeating: 1, count: 1920))) }
        let f = ipad.index(of: .videoFormat(width: 2264, height: 1488, parameterSets: [Data([1]), Data([2]), Data([3])]))
        let k = ipad.index(of: .videoFrame(ptsNanos: 1000, keyframe: true, data: Data([0, 0, 0, 1, 9])))
        check(f != nil && k != nil && f! < k!, "format before the key frame")
        check(ipad.has(.audioFormat(rate: 48000, channels: 2, device: 1)), "audio format")
        let before = engine.keyframes
        ipad.connection.send(.needKeyframe)
        wait("needKeyframe reaches the encoder") { engine.keyframes == before + 1 }

        congestion(link: link, engine: engine, ipad: ipad)

        // The iPad asks for 4:2:2: it reaches the encoder once per change.
        events = []
        ipad.connection.send(.videoChroma(mode: 1))
        wait("chroma set") { events.contains("setChroma 1") }
        ipad.connection.send(.videoChroma(mode: 9))
        ipad.connection.send(.videoChroma(mode: 0))
        wait("chroma back") { events.contains("setChroma 0") }
        check(events.filter { $0.hasPrefix("setChroma") } == ["setChroma 1", "setChroma 0"], "one call per change: \(events)")

        // The keyboard family: the phone tells its state after hello, and again at each change. The iPad's prefs reach the link.
        wait("keyboard state after hello") { ipad.has(.keyboardState(hardware: false, textWanted: false)) }
        check(link.padKeyboard == ScreenLink.PadKeyboard(), "no prefs yet: the default")
        link.setTextWanted(true)
        wait("text wanted sent") { ipad.has(.keyboardState(hardware: false, textWanted: true)) }
        hardware.with { $0 = true }
        NotificationCenter.default.post(name: .GCKeyboardDidConnect, object: nil)
        wait("hardware keyboard sent") { ipad.has(.keyboardState(hardware: true, textWanted: true)) }
        check(link.phoneHardware, "the link knows")
        let kbCount = ipad.received.with { $0.filter { if case .keyboardState = $0 { return true }; return false }.count }
        link.setTextWanted(true)
        NotificationCenter.default.post(name: .GCKeyboardDidConnect, object: nil)
        settle(0.2)
        check(ipad.received.with { $0.filter { if case .keyboardState = $0 { return true }; return false }.count } == kbCount, "no message without a change")
        ipad.connection.send(.keyboardPrefs(wish: 1, hideWithHardware: false, hardware: true))
        wait("prefs arrive") { link.padKeyboard.linked }
        check(link.padKeyboard == ScreenLink.PadKeyboard(linked: true, wish: .pad, hideWithHardware: false, padHardware: true), "prefs from the iPad: \(link.padKeyboard)")
        hardware.with { $0 = false }
        NotificationCenter.default.post(name: .GCKeyboardDidDisconnect, object: nil)
        wait("hardware gone sent") { ipad.has(.keyboardState(hardware: false, textWanted: true)) }
        link.setTextWanted(false)

        // The guest's sound outputs. An iPad linked plugs the iPad card. A guest with no helper has one card, whose sound follows the iPad.
        check(engine.soundPlans.last?.present == 0b0011, "iPhone and iPad cards after the link: \(String(describing: engine.soundPlans.last))")
        check(engine.soundPlans.last?.destination(of: .iphone) == .padLink && engine.soundPlans.last?.destination(of: .ipad) == .padLink,
              "no helper: the one card goes to the iPad")
        wait("devices sent after hello, no helper") { ipad.has(.soundDevices(devices: 0b0011, current: LinkMessage.soundNone, helper: false)) }
        ipad.connection.send(.soundDefault(device: 1))
        settle(0.2)
        check(!events.contains("want ipad"), "no helper: a choice does nothing")
        // The helper reports: the iPhone card is the phone's again, and the iPad is told the guest's list and default.
        engine.guest = SoundGuestView(plugged: 0b0011, guestHas: 0b0011, current: .iphone, helper: true)
        engine.onSoundReport?()
        wait("devices sent after the report") { ipad.has(.soundDevices(devices: 0b0011, current: 0, helper: true)) }
        check(engine.soundPlans.last?.destination(of: .iphone) == .phone, "a helper: iPhone plays on the phone")
        events = []
        ipad.connection.send(.soundDefault(device: 1))
        wait("the choice reaches the engine") { events.contains("want ipad") }
        ipad.connection.send(.soundDefault(device: 2))
        ipad.connection.send(.soundDefault(device: 77))
        settle(0.2)
        check(events == ["want ipad"], "outputs that do not exist are ignored: \(events)")
        engine.guest.current = .ipad
        engine.onSoundReport?()
        wait("the new default is sent") { ipad.has(.soundDevices(devices: 0b0011, current: 1, helper: true)) }
        let sentCount = ipad.received.with { $0.filter { if case .soundDevices = $0 { return true }; return false }.count }
        engine.onSoundReport?()
        settle(0.2)
        check(ipad.received.with { $0.filter { if case .soundDevices = $0 { return true }; return false }.count } == sentCount, "no message without a change")
        // The iPad reports a display: the guest may have the iPad display output.
        events = []
        ipad.connection.send(.displayAttached(true))
        wait("the iPad display output exists") { engine.soundPlans.last?.present == 0b1011 }
        check(engine.soundPlans.last?.destination(of: .ipadDisplay) == .padLink, "iPad display plays on the iPad")
        ipad.connection.send(.displayAttached(false))
        wait("and goes") { engine.soundPlans.last?.present == 0b0011 }
        // The phone's route: one local output, and "iPhone" with a display connected forces the speaker.
        engine.onSoundLocal?(.iphone)
        wait("the system's choice for the iPhone card alone") { outputs.with { $0.last } == .system }
        outputFails.with { $0 = 1 } // the next ask of the system fails once

        // A second hello changes the size and the scale of the running link, with no new connection.
        ipad.connection.send(.hello(version: LinkMessage.protocolVersion, width: 1032, height: 1376, scale: 1.5, hevc: true))
        wait("size and scale change") { display.externalScale == 1.5 }
        check(display.externalPixels == CGSize(width: 1032, height: 1376) && display.isRemote && !ipad.isClosed, "new size, same link")
        ipad.connection.send(.hello(version: LinkMessage.protocolVersion, width: 2266, height: 1488, scale: 2, hevc: true))
        wait("back to the first size") { display.externalScale == 2 && display.externalPixels == CGSize(width: 2266, height: 1488) }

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
        check(engine.soundPlans.last?.present == 0b0111, "a display on the iPhone: its sound output exists: \(String(describing: engine.soundPlans.last))")
        settle(0.2)
        check(outputs.with { $0.last } == .system, "the system refused the speaker: the route stays as it was")
        engine.onSoundLocal?(nil)
        engine.onSoundLocal?(.iphone)
        wait("the next change tries again, and the iPhone card forces the speaker (a display is connected)") { outputs.with { $0.last } == .builtInSpeaker }
        engine.onSoundLocal?(.iphoneDisplay)
        wait("the iPhone display output takes the system's route") { outputs.with { $0.last } == .system }
        wait("iPad paused") { ipad.has(.state(.paused)) }
        check(!display.isRemote && display.externalPixels == CGSize(width: 1920, height: 1080), "the wired monitor's pixels win")
        check(link.tool == nil && link.screenName == "Test iPad", "no take-back tool while a wire has the picture")
        check(engine.output == nil, "no encoder while a wire has the picture")
        events = []
        let pausedCount = ipad.received.with { $0.filter { $0 == .state(.running) }.count }
        display.disconnect(monitorID)
        wait("the iPhone display output goes") { engine.soundPlans.last?.present == 0b0011 }
        wait("iPad running again") { ipad.received.with { $0.filter { $0 == .state(.running) }.count } == pausedCount + 1 }
        check(display.isRemote && link.tool == .takeBack, "the iPad has the picture again")
        let noSound = events.filter { !$0.hasPrefix("applySound") }
        check(noSound.contains("startMedia 20000000 60") && noSound.last == "keyframe", "media again with the iPad's bitrate, and a key frame: \(events)")

        // Take the picture back: the link closes, and nothing connects until it is sent again.
        events = []
        let tTake = Date()
        link.toggleTakeBack()
        wait("iPad link closed") { ipad.isClosed }
        check(link.padKeyboard == ScreenLink.PadKeyboard(), "the keyboard prefs reset when the link ends")
        wait("the iPad's sound output goes with the link") { engine.soundPlans.last?.present == 0b0001 }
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

        // A new peer added while linked gets no listener yet.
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
        let last = FakeScreen(port: link.ports[screenID]!, key: key, identity: screenID)
        wait("linked") { last.has(.state(.running)) }
        link.machineState(2)
        wait("stopped arrives") { last.has(.state(.stopped)) }
        wait("closed") { last.isClosed }
        check(link.ports.isEmpty, "listeners stop with the machine")
        link.end()
    }
}
