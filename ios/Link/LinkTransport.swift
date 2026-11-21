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

    /// psk nil: plain TCP, for tests only. With a psk: TLS 1.2 with that pre-shared key.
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
        params.prohibitedInterfaceTypes = [.cellular]
        params.serviceClass = .interactiveVideo
        return params
    }
}

/// A phone found by the browser.
struct LinkEndpoint: Equatable {
    let deviceID: String
    let name: String
    /// TXT `for`: the screen a link listener serves.
    let forScreenID: String
    let endpoint: NWEndpoint
}

/// Where a connection's path goes, for the log.
struct LinkPathInfo: Equatable {
    var text: String

    init(text: String) { self.text = text }

    init(_ path: NWPath) {
        let types: [(NWInterface.InterfaceType, String)] = [(.wifi, "wifi"), (.wiredEthernet, "wired"), (.cellular, "cellular"),
                                                            (.loopback, "loopback"), (.other, "other")]
        let used = types.filter { path.usesInterfaceType($0.0) }.map { $0.1 }
        let available = path.availableInterfaces.map { "\($0.name):\($0.type)" }
        func host(_ e: NWEndpoint?) -> (text: String, iface: String?) {
            guard case let .hostPort(h, port)? = e else { return (e.map { "\($0)" } ?? "-", nil) }
            switch h {
            case let .ipv4(a): return ("\(a):\(port)", a.interface?.name)
            case let .ipv6(a): return ("\(a):\(port)", a.interface?.name)
            default: return ("\(h):\(port)", nil)
            }
        }
        let l = host(path.localEndpoint), r = host(path.remoteEndpoint)
        text = "status=\(path.status) used=\(used) available=\(available)"
            + " local=\(l.text) localIf=\(l.iface ?? "-") remote=\(r.text) remoteIf=\(r.iface ?? "-")"
            + " expensive=\(path.isExpensive) constrained=\(path.isConstrained)"
    }
}

/// Count, mean, minimum and maximum of a delay in seconds, a histogram, and the times of the values over 100 ms.
struct DelayStats: Equatable {
    static let spikeThreshold: TimeInterval = 0.1
    static let maxSpikes = 8
    /// Upper edges in seconds. A value goes in the first bucket with value below the edge. The last bucket has no edge.
    static let edges: [TimeInterval] = [0.02, 0.05, 0.1, 0.2]
    static let labels = ["<20", "20-50", "50-100", "100-200", ">200"]

    private(set) var count = 0
    private(set) var sum: TimeInterval = 0
    private(set) var min: TimeInterval = 0
    private(set) var max: TimeInterval = 0
    private(set) var buckets = [Int](repeating: 0, count: 5)
    /// The clock of each value over the threshold. At most `maxSpikes`.
    private(set) var spikeTimes: [TimeInterval] = []

    var mean: TimeInterval { count > 0 ? sum / Double(count) : 0 }

    static func bucket(for v: TimeInterval) -> Int { edges.firstIndex { v < $0 } ?? edges.count }

    mutating func add(_ v: TimeInterval, at clock: TimeInterval = LinkConnection.clock()) {
        min = count == 0 ? v : Swift.min(min, v)
        max = count == 0 ? v : Swift.max(max, v)
        sum += v
        count += 1
        buckets[Self.bucket(for: v)] += 1
        if v > Self.spikeThreshold, spikeTimes.count < Self.maxSpikes { spikeTimes.append(clock) }
    }

    /// "min/mean/max ms (n)" or "-" when empty.
    var text: String {
        count == 0 ? "-" : String(format: "%.0f/%.0f/%.0fms(n=%d)", min * 1000, mean * 1000, max * 1000, count)
    }

    /// "<20=12 20-50=3 50-100=0 100-200=1 >200=0" in ms.
    var histogramText: String {
        zip(Self.labels, buckets).map { "\($0)=\($1)" }.joined(separator: " ")
    }

    /// Offsets in ms of the values over 100 ms, from `origin` (the window start). "-" when none.
    func spikeText(since origin: TimeInterval) -> String {
        spikeTimes.isEmpty ? "-" : spikeTimes.map { String(Int((($0 - origin) * 1000).rounded())) }.joined(separator: ",")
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
    /// The path of the connection: once when it is ready (initial) and at each change. Runs on `queue`.
    var onPath: ((LinkPathInfo, _ initial: Bool) -> Void)?
    /// A line about the radio link, about every 2 seconds, on a Wi-Fi Aware link only. Runs on `queue`.
    var onMetrics: ((String) -> Void)?

    private let stream: LinkByteStream
    var transport: LinkTransportKind { stream.kind }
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

    init(stream: LinkByteStream, queue: DispatchQueue = DispatchQueue(label: "tuxedo.link.connection")) {
        self.stream = stream
        self.queue = queue
    }

    convenience init(connection: NWConnection, queue: DispatchQueue = DispatchQueue(label: "tuxedo.link.connection")) {
        self.init(stream: NWConnectionStream(connection), queue: queue)
    }

    convenience init(endpoint: NWEndpoint, parameters: NWParameters) {
        self.init(connection: NWConnection(to: endpoint, using: parameters))
    }

    /// Set the callbacks first.
    func start() {
        queue.async { [self] in
            guard !started else { return }
            started = true
            stream.onState = { [weak self] s in self?.handle(s) }
            stream.onPath = { [weak self] info in
                guard let self, self.state == .ready else { return }
                self.onPath?(info, false)
            }
            stream.onMetrics = { [weak self] text in
                guard let self, self.state == .ready else { return }
                self.onMetrics?(text)
            }
            stream.start(queue: queue)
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

    private func handle(_ s: LinkStreamState) {
        switch s {
        case .ready:
            guard !closed else { return }
            state = .ready
            if let text = stream.pathText { onPath?(LinkPathInfo(text: text), true) }
            onState?(.ready)
            startTimer()
            receive()
            pump()
        case let .failed(why): finish(why) // no retry: the owner reconnects
        case .cancelled: finish(nil)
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
        stream.receive(maximumLength: 64 * 1024) { [weak self] data, complete, error in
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
        stream.send(bytes) { [weak self] error in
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
        }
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
        stream.cancel()
        locked { videoPending = 0 }
        state = .closed(reason)
        onState?(state)
    }
}
