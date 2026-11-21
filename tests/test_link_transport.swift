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
        .audioFormat(rate: 48000, channels: 2), .audio(Data(repeating: 1, count: 1920)),
        .state(.hidden), .ping(77),
    ]

    /// Starts a listener with `serverPSK`, connects with `clientPSK`. Returns the two ends once the client settles.
    static func connect(serverPSK: Data?, clientPSK: Data?, expectReady: Bool)
        -> (listener: LinkListener, server: Box<LinkConnection?>, client: LinkConnection, clientState: Box<[LinkConnectionState]>) {
        let listener = LinkListener(deviceID: "dev", name: "test", mode: .link, psk: serverPSK, identity: "tuxedo")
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
        client.start()
        return (listener, server, client, states)
    }

    static func main() {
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
            // Pings from the timers may arrive in between, so compare without them.
            let strip: ([LinkMessage]) -> [LinkMessage] = { $0.filter { if case .ping = $0 { return false }; return true } }
            check(strip(atServer.with { $0 }).prefix(messages.count - 1) == strip(messages)[...], "server got them in order")
            check(strip(atClient.with { $0 }).prefix(messages.count - 1) == strip(messages)[...], "client got them in order")
            check(atServer.with { $0.contains(.ping(77)) } && atClient.with { $0.contains(.ping(77)) }, "ping arrived")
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

        // Pairing mode: plain TCP works.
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
