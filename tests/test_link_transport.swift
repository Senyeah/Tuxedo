// SPDX-License-Identifier: GPL-2.0-or-later
import Foundation
import Network
import Security

@main
struct LinkTransportTests {
    static func check(_ condition: Bool, _ message: String) {
        guard condition else { fatalError(message) }
    }

    final class Box<T> {
        private let lock = NSLock()
        private var v: T
        init(_ v: T) { self.v = v }
        func with<R>(_ f: (inout T) -> R) -> R { lock.lock(); defer { lock.unlock() }; return f(&v) }
    }

    static let lastPath = Box<LinkPathInfo?>(nil)

    static func wait(_ timeout: TimeInterval, _ cond: () -> Bool) -> Bool {
        let end = Date().addingTimeInterval(timeout)
        while Date() < end {
            if cond() { return true }
            Thread.sleep(forTimeInterval: 0.02)
        }
        return cond()
    }

    static let messages: [LinkMessage] = [
        .hello(version: 1, width: 2732, height: 2048, scale: 2, hevc: true),
        .touch(slot: 1, phase: 0, x: 100, y: 200), .touchFrame, .touchCancel,
        .mouse(dx: -5, dy: 6, buttons: 3, wheel: 120, pan: -120),
        .key(usage: 4, down: true), .needKeyframe,
        .videoFormat(width: 100, height: 50, parameterSets: [Data([1]), Data([2, 3]), Data([4, 5, 6])]),
        .videoFrame(ptsNanos: 42, keyframe: true, data: Data(repeating: 3, count: 200_000)),
        .audioFormat(rate: 48000, channels: 2, device: 1), .audio(Data(repeating: 1, count: 1920)),
        .state(.hidden), .ping(77),
    ]

    /// Starts a listener with `serverPSK`, connects with `clientPSK`. Returns the two ends once the client settles.
    static func connect(serverPSK: Data?, clientPSK: Data?, expectReady: Bool)
        -> (listener: LinkListener, server: Box<LinkConnection?>, client: LinkConnection, clientState: Box<[LinkConnectionState]>) {
        let listener = LinkListener(deviceID: "dev", name: "test", psk: serverPSK, identity: "tuxedo")
        let server = Box<LinkConnection?>(nil)
        let port = Box<NWEndpoint.Port?>(nil)
        listener.onConnection = { c in
            c.start()
            server.with { $0 = c }
        }
        listener.onReady = { p in port.with { $0 = p } }
        listener.onFailed = { e in fatalError("listener failed: \(e)") }
        do { try listener.start(advertise: false) } catch { fatalError("listener start: \(error)") }
        check(wait(5) { port.with { $0 != nil } }, "listener ready")

        let endpoint = NWEndpoint.hostPort(host: "127.0.0.1", port: port.with { $0! })
        let client = LinkConnection(endpoint: endpoint, parameters: LinkParameters.make(psk: clientPSK, identity: "tuxedo"))
        let states = Box<[LinkConnectionState]>([])
        client.onState = { s in states.with { $0.append(s) } }
        client.onPath = { info, _ in lastPath.with { $0 = info } }
        client.start()
        return (listener, server, client, states)
    }

    static func delayStats() {
        check(DelayStats.bucket(for: 0.0199) == 0 && DelayStats.bucket(for: 0.02) == 1 && DelayStats.bucket(for: 0.0499) == 1
              && DelayStats.bucket(for: 0.05) == 2 && DelayStats.bucket(for: 0.0999) == 2 && DelayStats.bucket(for: 0.1) == 3
              && DelayStats.bucket(for: 0.2) == 4 && DelayStats.bucket(for: 5) == 4 && DelayStats.bucket(for: 0) == 0, "bucket edges")
        var d = DelayStats()
        check(d.histogramText == "<20=0 20-50=0 50-100=0 100-200=0 >200=0" && d.spikeText(since: 0) == "-", "empty")
        for (v, at) in [(0.005, 10.0), (0.03, 10.1), (0.07, 10.2), (0.15, 10.5), (0.15, 10.9), (0.4, 11.0)] { d.add(v, at: at) }
        check(d.buckets == [1, 1, 1, 2, 1] && d.count == 6, "counts \(d.buckets)")
        check(d.histogramText == "<20=1 20-50=1 50-100=1 100-200=2 >200=1", d.histogramText)
        check(d.spikeText(since: 10) == "500,900,1000", d.spikeText(since: 10))
        check(d.max == 0.4 && d.min == 0.005, "min and max still work")
        var many = DelayStats()
        for i in 0..<20 { many.add(0.5, at: Double(i)) }
        check(many.spikeTimes.count == DelayStats.maxSpikes && many.buckets[4] == 20, "at most 8 spikes are kept, all are counted")
        check(LinkParameters.make(psk: nil, identity: nil).includePeerToPeer == false, "p2p is off unless asked")
        check(LinkParameters.make(psk: nil, identity: nil).serviceClass == .interactiveVideo
              && LinkParameters.make(psk: Data(repeating: 1, count: 32), identity: "x").includePeerToPeer == false, "parameters: interactive video, no peer-to-peer")
    }

    // MARK: the seam: LinkConnection runs on any LinkByteStream

    /// One end of an in-memory pipe. Bytes written at one end come out at the other, in order, in chunks of at most `chunk`.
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
        let chunk: Int
        private(set) var sent = 0

        init(kind: LinkTransportKind, chunk: Int = 7) { self.kind = kind; self.chunk = chunk }

        func start(queue: DispatchQueue) {
            self.queue = queue
            queue.async { self.onState?(.ready) }
        }

        func send(_ data: Data, completion: @escaping (Error?) -> Void) {
            lock.lock(); sent += data.count; lock.unlock()
            peer?.deliver(data)
            queue?.async { completion(nil) }
        }

        func receive(maximumLength: Int, completion: @escaping (Data?, Bool, Error?) -> Void) {
            lock.lock()
            waiting = completion
            maxLength = maximumLength
            lock.unlock()
            flush()
        }

        func cancel() { peer?.finishInput() }

        func emitMetrics(_ text: String) { queue?.async { self.onMetrics?(text) } }

        fileprivate func deliver(_ d: Data) { lock.lock(); inbox.append(d); lock.unlock(); flush() }
        fileprivate func finishInput() { lock.lock(); ended = true; lock.unlock(); flush() }

        private func flush() {
            lock.lock()
            guard let w = waiting, let q = queue else { lock.unlock(); return }
            if !inbox.isEmpty {
                let n = min(inbox.count, min(chunk, maxLength))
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

    static func seam() {
        let a = PipeStream(kind: .aware), b = PipeStream(kind: .network)
        a.peer = b; b.peer = a
        let ca = LinkConnection(stream: a), cb = LinkConnection(stream: b)
        check(ca.transport == .aware && cb.transport == .network, "the connection reports the stream's transport")
        let atA = Box<[LinkMessage]>([]), atB = Box<[LinkMessage]>([])
        let metrics = Box<[String]>([]), paths = Box<[String]>([]), closed = Box<String?>(nil)
        ca.onMessage = { m in atA.with { $0.append(m) } }
        cb.onMessage = { m in atB.with { $0.append(m) } }
        ca.onMetrics = { t in metrics.with { $0.append(t) } }
        ca.onPath = { info, initial in paths.with { $0.append("\(initial):\(info.text)") } }
        cb.onState = { if case let .closed(r) = $0 { closed.with { $0 = r ?? "nil" } } }
        ca.start(); cb.start()
        // Frames cut into 7-byte chunks still decode: the framing is above the stream.
        for m in messages { ca.send(m) }
        let ok = wait(10) { atB.with { $0.count } >= messages.count }
        let strip: ([LinkMessage]) -> [LinkMessage] = { $0.filter { if case .ping = $0 { return false }; return true } }
        let expected = strip(messages).filter { !$0.isVideoFrame } + strip(messages).filter { $0.isVideoFrame }
        check(ok && strip(atB.with { $0 }).prefix(expected.count) == expected[...], "all messages through a pipe in 7-byte chunks, in order")
        check(a.sent > 200_000, "the bytes went through the stream's send: \(a.sent)")
        check(wait(3) { paths.with { $0.first == "true:pipe" } }, "the first path comes from pathText")
        a.emitMetrics("aware signal=-50")
        check(wait(3) { metrics.with { $0 == ["aware signal=-50"] } }, "metrics reach the connection's callback")
        // A ping goes both ways, so both ends measure a round trip, and a peer that cancels is seen as closed.
        check(wait(6) { ca.statsSnapshot().rtt.count > 0 && cb.statsSnapshot().rtt.count > 0 }, "round trip over the seam")
        ca.close()
        check(wait(5) { closed.with { $0 } == "peer closed" }, "cancel on one stream ends the other connection: \(closed.with { $0 } ?? "-")")
        // Backpressure: a send that never completes keeps the video-busy flag up.
        let c = PipeStream(kind: .network), d = PipeStream(kind: .network)
        c.peer = d; d.peer = c
        let slow = LinkConnection(stream: StallStream(c))
        slow.start()
        _ = wait(2) { slow.state == .ready }
        slow.send(.videoFrame(ptsNanos: 1, keyframe: true, data: Data(repeating: 1, count: 1000)))
        check(slow.isVideoBusy, "busy at once")
        Thread.sleep(forTimeInterval: 0.3)
        check(slow.isVideoBusy, "still busy while the stream does not take the bytes")
        slow.close()
    }

    /// A stream whose send never completes, as a full socket.
    final class StallStream: LinkByteStream {
        private let inner: PipeStream
        init(_ i: PipeStream) { inner = i }
        var kind: LinkTransportKind { inner.kind }
        var onState: ((LinkStreamState) -> Void)? { get { inner.onState } set { inner.onState = newValue } }
        var onPath: ((LinkPathInfo) -> Void)? { get { inner.onPath } set { inner.onPath = newValue } }
        var onMetrics: ((String) -> Void)? { get { inner.onMetrics } set { inner.onMetrics = newValue } }
        var pathText: String? { nil }
        func start(queue: DispatchQueue) { inner.start(queue: queue) }
        func send(_ data: Data, completion: @escaping (Error?) -> Void) {}
        func receive(maximumLength: Int, completion: @escaping (Data?, Bool, Error?) -> Void) {}
        func cancel() { inner.cancel() }
    }

    static func main() {
        delayStats()
        let psk = Data((0..<32).map { UInt8($0) })

        // Right key: every message arrives, in order, in both directions.
        do {
            let (listener, server, client, clientState) = connect(serverPSK: psk, clientPSK: psk, expectReady: true)
            check(wait(5) { clientState.with { $0.contains(.ready) } && server.with { $0 != nil } }, "connected with the right key")
            let atServer = Box<[LinkMessage]>([]), atClient = Box<[LinkMessage]>([])
            server.with { $0!.onMessage = { m in atServer.with { $0.append(m) } } }
            client.onMessage = { m in atClient.with { $0.append(m) } }
            for m in messages { client.send(m) }
            for m in messages { server.with { $0!.send(m) } }
            let ok = wait(10) { atServer.with { $0.count } >= messages.count && atClient.with { $0.count } >= messages.count }
            check(ok, "all messages arrived: server \(atServer.with { $0.count }), client \(atClient.with { $0.count })")
            // Pings from the timers may arrive in between, so compare without them. The video frame waits behind the others.
            let strip: ([LinkMessage]) -> [LinkMessage] = { $0.filter { if case .ping = $0 { return false }; return true } }
            let expected = strip(messages).filter { !$0.isVideoFrame } + strip(messages).filter { $0.isVideoFrame }
            check(strip(atServer.with { $0 }).prefix(expected.count) == expected[...], "server got them in order, the frame last")
            check(strip(atClient.with { $0 }).prefix(expected.count) == expected[...], "client got them in order, the frame last")
            check(atServer.with { $0.contains(.ping(77)) } && atClient.with { $0.contains(.ping(77)) }, "ping arrived")
            check(wait(5) { lastPath.with { $0 != nil } }, "the path is reported")
            let path = lastPath.with { $0! }
            check(path.text.contains("status=satisfied") && path.text.contains("used=["), "path text: \(path.text)")
            print("path: \(path.text)")
            // A ping without the reply bit is echoed with it set, to the sender.
            let echo = LinkMessage.ping(77 | LinkMessage.pingReplyBit)
            check(wait(5) { atServer.with { $0.contains(echo) } && atClient.with { $0.contains(echo) } }, "ping 77 was echoed with the reply bit")
            // The timers' pings give a round trip on both ends.
            check(wait(6) { client.statsSnapshot().rtt.count > 0 && server.with { $0!.statsSnapshot().rtt.count > 0 } }, "both ends measure a round trip")
            let rtt = client.statsSnapshot().rtt
            check(rtt.max > 0 && rtt.max < 1, "loopback round trip is under a second: \(rtt.text)")

            // A burst of delta frames: after the first drop the rest are discarded, a key frame is asked for, and the key frame arrives.
            let before = atClient.with { $0.filter { $0.isVideoFrame }.count }
            for i in 0..<200 { server.with { $0!.send(.videoFrame(ptsNanos: UInt64(i), keyframe: false, data: Data(repeating: 1, count: 50_000))) } }
            check(wait(5) { server.with { $0!.takeNeedsKeyframe() } }, "a drop asks for a key frame")
            check(server.with { $0!.statsSnapshot().queueDrops } > 0, "the drops are counted")
            server.with { $0!.send(.videoFrame(ptsNanos: 999, keyframe: true, data: Data(repeating: 2, count: 50_000))) }
            check(wait(10) { atClient.with { $0.contains { if case .videoFrame(999, true, _) = $0 { return true }; return false } } }, "key frame arrived")
            let frames = atClient.with { $0.filter { $0.isVideoFrame }.count } - before - 1
            check(frames < 200, "frames after the first drop are discarded")
            check(!atClient.with { $0.contains { if case .videoFrame(199, _, _) = $0 { return true }; return false } }, "last delta frame did not arrive")
            print("burst: \(frames) of 200 delta frames delivered, then the key frame")

            // Close from one side is seen on the other.
            let serverClosed = Box(false)
            server.with { $0!.onState = { if case .closed = $0 { serverClosed.with { $0 = true } } } }
            client.close()
            check(wait(5) { serverClosed.with { $0 } }, "peer sees the close")
            check(client.state == .closed(nil) || { if case .closed = client.state { return true }; return false }(), "client closed")
            listener.stop()
        }

        // Wrong key: the handshake must fail and the connection must never be ready.
        do {
            let wrong = Data((0..<32).map { UInt8($0 ^ 0xFF) })
            let (listener, server, client, clientState) = connect(serverPSK: psk, clientPSK: wrong, expectReady: false)
            let closed = wait(10) { clientState.with { $0.contains { if case .closed = $0 { return true }; return false } } }
            check(closed, "wrong key must close the client")
            check(!clientState.with { $0.contains(.ready) }, "wrong key must never be ready")
            check(server.with { $0 }?.state != .ready, "server end never ready")
            client.close()
            listener.stop()
        }

        // No key on one side: also fails.
        do {
            let (listener, _, client, clientState) = connect(serverPSK: psk, clientPSK: nil, expectReady: false)
            let closed = wait(10) { clientState.with { $0.contains { if case .closed = $0 { return true }; return false } } }
            // Plain TCP is ready at once. The server drops it on the first bytes, so nothing is delivered and it closes.
            check(closed, "plain client against a TLS listener ends closed")
            client.close()
            listener.stop()
        }

        // Plain TCP works (tests only).
        do {
            let (listener, server, client, clientState) = connect(serverPSK: nil, clientPSK: nil, expectReady: true)
            check(wait(5) { clientState.with { $0.contains(.ready) } && server.with { $0 != nil } }, "plain connection")
            let got = Box<[LinkMessage]>([])
            server.with { $0!.onMessage = { m in got.with { $0.append(m) } } }
            client.send(.touchFrame)
            check(wait(5) { got.with { $0.contains(.touchFrame) } }, "plain message")
            client.close()
            listener.stop()
        }

        // Several PSKs on one listener: the handshake picks the right key, but the server cannot name the peer.
        do {
            let keyA = Data((0..<32).map { UInt8($0) }), keyB = Data((0..<32).map { UInt8($0 &+ 100) })
            let l = try! NWListener(using: LinkParameters.make(psks: [LinkPSK(identity: "screen-A", key: keyA), LinkPSK(identity: "screen-B", key: keyB)]), on: .any)
            let kept = Box<[NWConnection]>([])
            let seen = Box<[[String]]>([]) // what sec_protocol_metadata reports at each server end
            let port = Box<NWEndpoint.Port?>(nil)
            l.newConnectionHandler = { c in
                kept.with { $0.append(c) }
                c.stateUpdateHandler = { s in
                    guard case .ready = s, let m = c.metadata(definition: NWProtocolTLS.definition) as? NWProtocolTLS.Metadata else { return }
                    var ids: [String] = []
                    sec_protocol_metadata_access_pre_shared_keys(m.securityProtocolMetadata) { _, id in
                        ids.append(String(decoding: Data(id as AnyObject as! DispatchData), as: UTF8.self))
                    }
                    seen.with { $0.append(ids) }
                }
                c.start(queue: .global())
            }
            l.stateUpdateHandler = { s in if case .ready = s { port.with { $0 = l.port } } }
            l.start(queue: .global())
            check(wait(5) { port.with { $0 != nil } }, "multi listener ready")
            let ep = NWEndpoint.hostPort(host: "127.0.0.1", port: port.with { $0! })
            func dial(_ id: String, _ key: Data) -> (LinkConnection, Box<[LinkConnectionState]>) {
                let c = LinkConnection(endpoint: ep, parameters: LinkParameters.make(psk: key, identity: id))
                let st = Box<[LinkConnectionState]>([])
                c.onState = { s in st.with { $0.append(s) } }
                c.start()
                return (c, st)
            }
            func isClosed(_ st: Box<[LinkConnectionState]>) -> Bool { st.with { $0.contains { if case .closed = $0 { return true }; return false } } }
            let (a, sa) = dial("screen-A", keyA)
            let (b, sb) = dial("screen-B", keyB)
            check(wait(5) { sa.with { $0.contains(.ready) } && sb.with { $0.contains(.ready) } }, "both peers connect")
            check(wait(5) { seen.with { $0.count } == 2 }, "both server ends ready")
            check(seen.with { $0.allSatisfy { Set($0) == ["screen-A", "screen-B"] } }, "server metadata lists every key, not the one used")
            let (c, sc) = dial("screen-C", keyA)
            check(wait(10) { isClosed(sc) } && !sc.with { $0.contains(.ready) }, "unknown identity fails")
            let (d, sd) = dial("screen-A", keyB)
            check(wait(10) { isClosed(sd) } && !sd.with { $0.contains(.ready) }, "wrong key for an identity fails")
            for x in [a, b, c, d] { x.close() }
            l.cancel()
        }

        // One listener per peer: the listener that accepted names the peer. A key for another listener fails.
        do {
            let keyA = Data((0..<32).map { UInt8($0) }), keyB = Data((0..<32).map { UInt8($0 &+ 100) })
            let (lisA, srvA, cliA, stA) = connect(serverPSK: keyA, clientPSK: keyA, expectReady: true)
            check(wait(5) { stA.with { $0.contains(.ready) } && srvA.with { $0 != nil } }, "peer A on its own listener")
            let (lisB, _, cliB, stB) = connect(serverPSK: keyB, clientPSK: keyA, expectReady: false)
            check(wait(10) { stB.with { $0.contains { if case .closed = $0 { return true }; return false } } }, "A's key on B's listener fails")
            check(!stB.with { $0.contains(.ready) }, "never ready")
            cliA.close(); cliB.close(); lisA.stop(); lisB.stop()
        }

        // Missed pings close the link: a peer that stays silent.
        do {
            let listener = NWListener.silent()
            let (port, l) = listener
            let client = LinkConnection(endpoint: .hostPort(host: "127.0.0.1", port: port), parameters: LinkParameters.make(psk: nil, identity: nil))
            let states = Box<[LinkConnectionState]>([])
            client.onState = { s in states.with { $0.append(s) } }
            client.start()
            let t0 = Date()
            check(wait(10) { states.with { $0.contains { if case .closed("no ping") = $0 { return true }; return false } } }, "silent peer is closed")
            let dt = Date().timeIntervalSince(t0)
            check(dt > 2 && dt < 5, "closed after about 3 pings, took \(dt)")
            l.cancel()
        }

        seam()
        print("link transport tests passed")
    }
}

extension NWListener {
    /// A plain TCP listener that accepts and never sends.
    static func silent() -> (NWEndpoint.Port, NWListener) {
        let l = try! NWListener(using: .tcp, on: .any)
        let keep = Box2()
        l.newConnectionHandler = { c in c.start(queue: .global()); keep.add(c) }
        let port = LinkTransportTests.Box<NWEndpoint.Port?>(nil)
        l.stateUpdateHandler = { s in if case .ready = s { port.with { $0 = l.port } } }
        l.start(queue: .global())
        _ = LinkTransportTests.wait(5) { port.with { $0 != nil } }
        return (port.with { $0! }, l)
    }
}

final class Box2 {
    private var items: [NWConnection] = []
    func add(_ c: NWConnection) { items.append(c) }
}
