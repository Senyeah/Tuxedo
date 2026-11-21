// SPDX-License-Identifier: GPL-2.0-or-later
import Foundation
import Network
import Security

/// One pre-shared key and the identity that selects it.
struct LinkPSK: Equatable {
    let identity: String
    let key: Data
}

enum LinkParameters {
    static let serviceType = "_tuxedo-screen._tcp"

    /// psk nil: plain TCP, for pairing only. With a psk: TLS 1.2 with that pre-shared key.
    static func make(psk: Data?, identity: String?) -> NWParameters {
        make(psks: psk.map { [LinkPSK(identity: identity ?? "tuxedo", key: $0)] } ?? [])
    }

    /// Empty: plain TCP. Else TLS 1.2 with each key added. A listener accepts any of them.
    static func make(psks: [LinkPSK]) -> NWParameters {
        let tcpOptions = NWProtocolTCP.Options()
        tcpOptions.noDelay = true
        let params: NWParameters
        if !psks.isEmpty {
            let tls = NWProtocolTLS.Options()
            let sec = tls.securityProtocolOptions
            for p in psks {
                let key = p.key.withUnsafeBytes { DispatchData(bytes: $0) }
                let id = Data(p.identity.utf8).withUnsafeBytes { DispatchData(bytes: $0) }
                sec_protocol_options_add_pre_shared_key(sec, key as __DispatchData, id as __DispatchData)
            }
            sec_protocol_options_append_tls_ciphersuite(sec, tls_ciphersuite_t(rawValue: UInt16(TLS_PSK_WITH_AES_128_GCM_SHA256))!)
            sec_protocol_options_set_min_tls_protocol_version(sec, .TLSv12)
            sec_protocol_options_set_max_tls_protocol_version(sec, .TLSv12)
            params = NWParameters(tls: tls, tcp: tcpOptions)
        } else {
            params = NWParameters(tls: nil, tcp: tcpOptions)
        }
        params.includePeerToPeer = true
        params.prohibitedInterfaceTypes = [.cellular]
        return params
    }
}

/// Which key a connection uses: `pair` is plain TCP for pairing, `link` is TLS with the stored key.
enum LinkMode: String {
    case pair, link
}

/// A screen or phone found by the browser.
struct LinkEndpoint: Equatable {
    let deviceID: String
    let name: String
    let mode: LinkMode
    /// TXT `for`: the screen a link listener serves. Nil in pairing mode.
    let forScreenID: String?
    let endpoint: NWEndpoint
}

/// Count, mean, minimum and maximum of a delay in seconds.
struct DelayStats: Equatable {
    private(set) var count = 0
    private(set) var sum: TimeInterval = 0
    private(set) var min: TimeInterval = 0
    private(set) var max: TimeInterval = 0

    var mean: TimeInterval { count > 0 ? sum / Double(count) : 0 }

    mutating func add(_ v: TimeInterval) {
        min = count == 0 ? v : Swift.min(min, v)
        max = count == 0 ? v : Swift.max(max, v)
        sum += v
        count += 1
    }

    /// "min/mean/max ms (n)" or "-" when empty.
    var text: String {
        count == 0 ? "-" : String(format: "%.0f/%.0f/%.0fms(n=%d)", min * 1000, mean * 1000, max * 1000, count)
    }
}

/// What a connection counted. `rtt` and `writeDelay` cover the time since the last snapshot taken with `resetWindow`.
struct LinkConnectionStats: Equatable {
    var videoFrames: UInt64 = 0
    var videoBytes: UInt64 = 0
    var largestVideo = 0
    var audioBytes: UInt64 = 0
    /// Video frames the queue dropped.
    var queueDrops = 0
    /// Key frames asked for because of a queue drop.
    var queueKeyRequests = 0
    /// Ping to its reply, by way of both queues.
    var rtt = DelayStats()
    /// The encoder's frame given to `send` until the network stack took it.
    var writeDelay = DelayStats()
}

enum LinkConnectionState: Equatable {
    case connecting, ready
    case closed(String?) // the reason, nil for a close by this side
}

/// One link connection. All callbacks run on `queue`.
final class LinkConnection {
    static let pingInterval: TimeInterval = 1
    static let maxMissedPings = 3

    let queue: DispatchQueue
    var onMessage: ((LinkMessage) -> Void)?
    var onState: ((LinkConnectionState) -> Void)?

    private let connection: NWConnection
    private var decoder = LinkDecoder()
    private var outgoing = FrameQueue()
    private var sending = false
    private var closed = false
    private var started = false
    private var receivePaused = false
    private var receiving = false
    private var timer: DispatchSourceTimer?
    private var missed = 0
    private var pingCounter: UInt32 = 0
    private var pingSentAt: [UInt32: TimeInterval] = [:]
    private(set) var state: LinkConnectionState = .connecting
    /// The frame in flight, and when each video frame was given to `send`. Queue only.
    private var inFlightVideo: UInt64?
    private var videoGivenAt: [UInt64: TimeInterval] = [:]

    /// Read from any thread: the counters, the pending video frames and the key frame flag.
    private let lock = NSLock()
    private var videoPending = 0
    private var needsKey = false
    private var freeHandler: (() -> Void)?
    private var counted = LinkConnectionStats()

    static func clock() -> TimeInterval { ProcessInfo.processInfo.systemUptime }

    init(connection: NWConnection, queue: DispatchQueue = DispatchQueue(label: "tuxedo.link.connection")) {
        self.connection = connection
        self.queue = queue
    }

    convenience init(endpoint: NWEndpoint, parameters: NWParameters) {
        self.init(connection: NWConnection(to: endpoint, using: parameters))
    }

    /// Set the callbacks first.
    func start() {
        queue.async { [self] in
            guard !started else { return }
            started = true
            connection.stateUpdateHandler = { [weak self] s in self?.handle(s) }
            connection.start(queue: queue)
        }
    }

    func send(_ m: LinkMessage) {
        let at = Self.clock()
        if m.isVideoFrame { locked { videoPending += 1 } }
        queue.async { [self] in
            guard !closed else {
                if m.isVideoFrame { locked { videoPending -= 1 } }
                return
            }
            let before = outgoing.droppedVideo
            outgoing.push(m)
            let lost = outgoing.droppedVideo - before
            let key = outgoing.takeNeedsKeyframe()
            locked {
                if case let .videoFrame(pts, _, data) = m {
                    counted.largestVideo = max(counted.largestVideo, data.count)
                    videoGivenAt[pts] = at
                }
                if lost > 0 {
                    videoPending -= lost
                    counted.queueDrops += lost
                    // Forget the times of frames that are neither in flight nor waiting.
                    let keep = [inFlightVideo, outgoing.waitingVideoPts].compactMap { $0 }
                    videoGivenAt = videoGivenAt.filter { keep.contains($0.key) }
                }
                if key {
                    needsKey = true
                    counted.queueKeyRequests += 1
                }
            }
            pump()
            if lost > 0 { freeIfIdle() }
        }
    }

    private func locked<R>(_ body: () -> R) -> R {
        lock.lock()
        defer { lock.unlock() }
        return body()
    }

    /// True while a video frame waits for the network: queued behind the frame in flight, or in flight and not yet taken
    /// by the network stack. Cheap and safe from any thread.
    var isVideoBusy: Bool { locked { videoPending > 0 } }

    /// Called on `queue` when the last pending video frame has left (not called for a close). Safe to set from any thread.
    func setOnVideoFree(_ handler: (() -> Void)?) { locked { freeHandler = handler } }

    private func freeIfIdle() {
        let handler: (() -> Void)? = locked { videoPending <= 0 ? freeHandler : nil }
        handler?()
    }

    /// True once if a frame was dropped. Call it before the encoder makes a frame. Safe from any thread, never waits for `queue`.
    func takeNeedsKeyframe() -> Bool {
        locked {
            defer { needsKey = false }
            return needsKey
        }
    }

    /// The counters. With `resetWindow` the delay statistics start again.
    func statsSnapshot(resetWindow: Bool = false) -> LinkConnectionStats {
        locked {
            let s = counted
            if resetWindow {
                counted.rtt = DelayStats()
                counted.writeDelay = DelayStats()
            }
            return s
        }
    }

    func close() {
        queue.async { [self] in finish(nil) }
    }

    private func handle(_ s: NWConnection.State) {
        switch s {
        case .ready:
            guard !closed else { return }
            state = .ready
            onState?(.ready)
            startTimer()
            receive()
            pump()
        case let .failed(e): finish("\(e)")
        case .cancelled: finish(nil)
        case let .waiting(e): finish("\(e)") // no retry: the owner reconnects
        default: break
        }
    }

    /// For tests: a receiver that stops reading makes the sender's socket buffers fill, as a slow link does.
    func setReceivePaused(_ on: Bool) {
        queue.async { [self] in
            receivePaused = on
            if !on { receive() }
        }
    }

    private func receive() {
        guard !receivePaused, !receiving, !closed else { return }
        receiving = true
        connection.receive(minimumIncompleteLength: 1, maximumLength: 64 * 1024) { [weak self] data, _, complete, error in
            guard let self else { return }
            self.receiving = false
            guard !self.closed else { return }
            if let data, !data.isEmpty {
                do {
                    for m in try self.decoder.feed(data) {
                        self.missed = 0
                        if case let .ping(n) = m { self.handlePing(n) }
                        self.onMessage?(m)
                    }
                } catch {
                    self.finish("bad data: \(error)")
                    return
                }
            }
            if let error { self.finish("\(error)"); return }
            if complete { self.finish("peer closed"); return }
            self.receive()
        }
    }

    /// A ping is echoed with the reply bit set. A reply gives the round trip.
    private func handlePing(_ n: UInt32) {
        if n & LinkMessage.pingReplyBit == 0 {
            outgoing.push(.ping(n | LinkMessage.pingReplyBit))
            pump()
        } else if let sent = pingSentAt.removeValue(forKey: n & ~LinkMessage.pingReplyBit) {
            let rtt = Self.clock() - sent
            locked { counted.rtt.add(rtt) }
        }
    }

    private func pump() {
        guard state == .ready, !sending, !closed, let m = outgoing.pop() else { return }
        sending = true
        var videoPts: UInt64?
        var audioBytes = 0
        switch m {
        case let .videoFrame(pts, _, _): videoPts = pts
        case let .audio(d): audioBytes = d.count
        default: break
        }
        inFlightVideo = videoPts
        let bytes = LinkCodec.encode(m)
        connection.send(content: bytes, completion: .contentProcessed { [weak self] error in
            guard let self else { return }
            self.queue.async {
                self.sending = false
                self.inFlightVideo = nil
                if let error { self.finish("\(error)"); return }
                if let pts = videoPts {
                    let given = self.videoGivenAt.removeValue(forKey: pts)
                    self.locked {
                        self.videoPending -= 1
                        self.counted.videoFrames += 1
                        self.counted.videoBytes += UInt64(bytes.count)
                        if let given { self.counted.writeDelay.add(Self.clock() - given) }
                    }
                } else if audioBytes > 0 {
                    self.locked { self.counted.audioBytes += UInt64(audioBytes) }
                }
                self.pump()
                if videoPts != nil { self.freeIfIdle() }
            }
        })
    }

    private func startTimer() {
        let t = DispatchSource.makeTimerSource(queue: queue)
        t.schedule(deadline: .now() + Self.pingInterval, repeating: Self.pingInterval)
        t.setEventHandler { [weak self] in
            guard let self, !self.closed else { return }
            self.missed += 1
            if self.missed >= Self.maxMissedPings { self.finish("no ping"); return }
            self.pingCounter = (self.pingCounter &+ 1) & ~LinkMessage.pingReplyBit
            if self.pingSentAt.count > 8 { self.pingSentAt.removeAll() }
            self.pingSentAt[self.pingCounter] = Self.clock()
            self.outgoing.push(.ping(self.pingCounter))
            self.pump()
        }
        timer = t
        t.resume()
    }

    private func finish(_ reason: String?) {
        guard !closed else { return }
        closed = true
        timer?.cancel()
        timer = nil
        connection.stateUpdateHandler = nil
        connection.cancel()
        locked { videoPending = 0 }
        state = .closed(reason)
        onState?(state)
    }
}

/// Phone side: advertises the service and accepts connections.
final class LinkListener {
    let queue = DispatchQueue(label: "tuxedo.link.listener")
    var onConnection: ((LinkConnection) -> Void)?
    /// Pairing needs the bare connection: it has its own framing. Replaces `onConnection` when set. Runs on `queue`.
    var onRawConnection: ((NWConnection) -> Void)?
    /// Called with the port once the listener is ready.
    var onReady: ((NWEndpoint.Port) -> Void)?
    var onFailed: ((String) -> Void)?

    private let deviceID: String
    private let name: String
    private let mode: LinkMode
    private let psk: Data?
    private let identity: String?
    /// The screen this listener serves, advertised as TXT `for`. Nil in pairing mode.
    let forScreenID: String?
    private var listener: NWListener?

    init(deviceID: String, name: String, mode: LinkMode, psk: Data?, identity: String?, forScreenID: String? = nil) {
        self.deviceID = deviceID
        self.name = name
        self.mode = mode
        self.psk = psk
        self.identity = identity
        self.forScreenID = forScreenID
    }

    /// advertise false and a fixed port are for tests.
    func start(port: NWEndpoint.Port = .any, advertise: Bool = true) throws {
        let l = try NWListener(using: LinkParameters.make(psk: psk, identity: identity), on: port)
        if advertise {
            var txt = NWTXTRecord()
            txt["id"] = deviceID
            txt["mode"] = mode.rawValue
            if let forScreenID { txt["for"] = forScreenID }
            l.service = NWListener.Service(name: name, type: LinkParameters.serviceType, txtRecord: txt)
        }
        l.newConnectionHandler = { [weak self] c in
            guard let self else { return }
            if let raw = self.onRawConnection { raw(c); return }
            let conn = LinkConnection(connection: c)
            self.onConnection?(conn)
        }
        l.stateUpdateHandler = { [weak self] s in
            switch s {
            case .ready: if let p = l.port { self?.onReady?(p) }
            case let .failed(e): self?.onFailed?("\(e)")
            default: break
            }
        }
        listener = l
        l.start(queue: queue)
    }

    func stop() {
        listener?.cancel()
        listener = nil
    }
}

/// Screen side: browses for phones and connects.
final class LinkBrowser {
    let queue = DispatchQueue(label: "tuxedo.link.browser")
    /// The phones now in range. Runs on `queue`.
    var onResults: (([LinkEndpoint]) -> Void)?
    var onFailed: ((String) -> Void)?

    private var browser: NWBrowser?

    func start() {
        let b = NWBrowser(for: .bonjourWithTXTRecord(type: LinkParameters.serviceType, domain: nil),
                          using: LinkParameters.make(psk: nil, identity: nil))
        b.browseResultsChangedHandler = { [weak self] results, _ in
            self?.onResults?(results.compactMap(Self.endpoint))
        }
        b.stateUpdateHandler = { [weak self] s in
            if case let .failed(e) = s { self?.onFailed?("\(e)") }
        }
        browser = b
        b.start(queue: queue)
    }

    func stop() {
        browser?.cancel()
        browser = nil
    }

    /// psk nil connects in pairing mode.
    func connect(to peer: LinkEndpoint, psk: Data?, identity: String?) -> LinkConnection {
        LinkConnection(endpoint: peer.endpoint, parameters: LinkParameters.make(psk: psk, identity: identity))
    }

    private static func endpoint(_ r: NWBrowser.Result) -> LinkEndpoint? {
        guard case let .service(name, _, _, _) = r.endpoint, case let .bonjour(txt) = r.metadata,
              let id = txt["id"], let m = txt["mode"], let mode = LinkMode(rawValue: m) else { return nil }
        return LinkEndpoint(deviceID: id, name: name, mode: mode, forScreenID: txt["for"], endpoint: r.endpoint)
    }
}
