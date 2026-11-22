// SPDX-License-Identifier: GPL-2.0-or-later
import Foundation

@main
struct LinkCodecTests {
    static func check(_ condition: Bool, _ message: String) {
        guard condition else { fatalError(message) }
    }

    static let samples: [LinkMessage] = [
        .hello(version: 1, width: 2732, height: 2048, scale: 2, hevc: true),
        .hello(version: 65535, width: 0, height: UInt32.max, scale: 1.5, hevc: false),
        .touch(slot: 3, phase: 1, x: 32767, y: 0),
        .touchFrame, .touchCancel,
        .mouse(dx: -32768, dy: 32767, buttons: 0b11111, wheel: -120, pan: 240),
        .key(usage: 0x2C, down: true), .key(usage: 0xE7, down: false),
        .needKeyframe, .videoBitrate(bps: 12_000_000), .videoBitrate(bps: 0), .videoBitrate(bps: UInt32.max),
        .videoChroma(mode: 0), .videoChroma(mode: 1), .videoChroma(mode: 255),
        .keyboardPrefs(wish: 0, hideWithHardware: true, hardware: false), .keyboardPrefs(wish: 1, hideWithHardware: false, hardware: true),
        .keyboardState(hardware: true, textWanted: false), .keyboardState(hardware: false, textWanted: true),
        .soundDefault(device: 0), .soundDefault(device: 3), .soundDefault(device: 255),
        .displayAttached(true), .displayAttached(false),
        .soundDevices(devices: 0b0011, current: 1, helper: true), .soundDevices(devices: 0, current: LinkMessage.soundNone, helper: false),
        .videoFormat(width: 1920, height: 1080, parameterSets: [Data([1, 2, 3]), Data([4]), Data(repeating: 9, count: 300)]),
        .videoFormat(width: 1, height: 1, parameterSets: []),
        .videoFrame(ptsNanos: UInt64.max - 5, keyframe: true, data: Data(repeating: 7, count: 5000)),
        .videoFrame(ptsNanos: 0, keyframe: false, data: Data()),
        .audioFormat(rate: 48000, channels: 2, device: 1), .audioFormat(rate: 44100, channels: 1, device: 3), .audioFormat(rate: 48000, channels: 2, device: 0),
        .audio(Data([0, 1, 0xFF, 0x80])), .audio(Data()),
        .state(.running), .state(.paused), .state(.hidden), .state(.stopped),
        .videoAck(ptsNanos: 0), .videoAck(ptsNanos: UInt64.max - 1),
        .cursorImage(serial: 7, width: 2, height: 1, hotX: 1, hotY: 0, bgra: Data([1, 2, 3, 4, 5, 6, 7, 8])),
        .cursorImage(serial: UInt32.max, width: 256, height: 256, hotX: 255, hotY: 255, bgra: Data(repeating: 9, count: 256 * 256 * 4)),
        .cursorMove(x: 10, y: 20, visible: true, serial: 7), .cursorMove(x: -5, y: Int32.min, visible: false, serial: 0),
        .cursorMove(x: Int32.max, y: -1, visible: true, serial: UInt32.max),
        .peerIdentity(deviceID: "3F2504E0-4F89-11D3-9A0C-0305E82C3301", name: "Kitchen iPad"), .peerIdentity(deviceID: "A", name: ""),
        .fallbackKey(deviceID: "B", name: "Sam\u{2019}s iPhone", key: Data(repeating: 0xAB, count: 32)),
        .ping(0xDEADBEEF),
    ]

    static func decodeAll(_ d: Data) throws -> [LinkMessage] {
        var dec = LinkDecoder()
        return try dec.feed(d)
    }

    static func throwsError(_ d: Data, _ expected: LinkCodecError? = nil) -> Bool {
        do { _ = try decodeAll(d); return false } catch {
            if let expected { return (error as? LinkCodecError) == expected }
            return true
        }
    }

    static func raw(_ type: UInt8, _ payload: [UInt8]) -> Data {
        var d = Data([type]); d.put(UInt32(payload.count)); d.append(contentsOf: payload)
        return d
    }

    static func main() throws {
        // Round trip and the layout of one message.
        for m in samples { check(try decodeAll(LinkCodec.encode(m)) == [m], "round trip \(m)") }
        check(LinkCodec.encode(.touch(slot: 3, phase: 1, x: 0x0102, y: 0x0304)) == Data([2, 0, 0, 0, 6, 3, 1, 1, 2, 3, 4]), "touch layout")
        check(LinkCodec.encode(.ping(1)) == Data([32, 0, 0, 0, 4, 0, 0, 0, 1]), "ping layout")
        check(LinkCodec.encode(.videoAck(ptsNanos: 0x0102)) == Data([21, 0, 0, 0, 8, 0, 0, 0, 0, 0, 0, 1, 2]), "videoAck layout")
        check(throwsError(raw(21, [0, 0, 0])), "short videoAck")
        check(LinkCodec.encode(.videoBitrate(bps: 0x01020304)) == Data([8, 0, 0, 0, 4, 1, 2, 3, 4]), "videoBitrate layout")
        check(throwsError(raw(8, [0, 0, 1])), "short videoBitrate")
        check(throwsError(raw(8, [0, 0, 0, 0, 0])), "long videoBitrate")
        check(LinkCodec.encode(.videoChroma(mode: 1)) == Data([9, 0, 0, 0, 1, 1]), "videoChroma layout")
        check(throwsError(raw(9, [])), "short videoChroma")
        check(throwsError(raw(9, [0, 1])), "long videoChroma")
        check(LinkCodec.encode(.keyboardPrefs(wish: 1, hideWithHardware: true, hardware: false)) == Data([10, 0, 0, 0, 3, 1, 1, 0]), "keyboardPrefs layout")
        check(throwsError(raw(10, [1, 1])), "short keyboardPrefs")
        check(throwsError(raw(10, [1, 1, 0, 0])), "long keyboardPrefs")
        check(LinkCodec.encode(.keyboardState(hardware: true, textWanted: true)) == Data([26, 0, 0, 0, 2, 1, 1]), "keyboardState layout")
        check(throwsError(raw(26, [1])), "short keyboardState")
        check(throwsError(raw(26, [1, 0, 0])), "long keyboardState")
        check(LinkCodec.encode(.soundDefault(device: 2)) == Data([11, 0, 0, 0, 1, 2]), "soundDefault layout")
        check(throwsError(raw(11, [])), "short soundDefault")
        check(throwsError(raw(11, [1, 1])), "long soundDefault")
        check(LinkCodec.encode(.displayAttached(true)) == Data([12, 0, 0, 0, 1, 1]), "displayAttached layout")
        check(throwsError(raw(12, [])), "short displayAttached")
        check(throwsError(raw(12, [1, 1])), "long displayAttached")
        check(LinkCodec.encode(.soundDevices(devices: 0b1011, current: 255, helper: true)) == Data([27, 0, 0, 0, 3, 11, 255, 1]), "soundDevices layout")
        check(throwsError(raw(27, [1, 1])), "short soundDevices")
        check(throwsError(raw(27, [1, 1, 1, 1])), "long soundDevices")
        check(LinkCodec.encode(.audioFormat(rate: 48000, channels: 2, device: 3)) == Data([18, 0, 0, 0, 6, 0, 0, 0xBB, 0x80, 2, 3]), "audioFormat layout")
        check(try decodeAll(raw(18, [0, 0, 0xBB, 0x80, 2])) == [.audioFormat(rate: 48000, channels: 2, device: 1)], "a phone from before the devices: the iPad's stream")
        check(throwsError(raw(18, [0, 0, 0xBB, 0x80])), "short audioFormat")
        check(throwsError(raw(18, [0, 0, 0xBB, 0x80, 2, 3, 4])), "long audioFormat")
        keyExchange()

        check(LinkCodec.encode(.cursorMove(x: 0x0102, y: -1, visible: true, serial: 3))
              == Data([23, 0, 0, 0, 13, 0, 0, 1, 2, 0xFF, 0xFF, 0xFF, 0xFF, 1, 0, 0, 0, 3]), "cursorMove layout")
        check(LinkCodec.encode(.cursorImage(serial: 1, width: 1, height: 1, hotX: 0, hotY: 0, bgra: Data([9, 8, 7, 6])))
              == Data([22, 0, 0, 0, 16, 0, 0, 0, 1, 0, 1, 0, 1, 0, 0, 0, 0, 9, 8, 7, 6]), "cursorImage layout")
        check(throwsError(raw(23, [0, 0, 0]), .badPayloadSize(type: 23)), "short cursorMove")
        check(throwsError(raw(22, [0, 0, 0, 1, 0, 1, 0, 1, 0, 0, 0, 0, 1, 2, 3]), .badPayloadSize(type: 22)), "short cursor pixels")
        check(throwsError(raw(22, [0, 0, 0, 1, 0, 0, 0, 1, 0, 0, 0, 0]), .badValue(type: 22)), "cursor width 0")
        let big = [UInt8](repeating: 0, count: 257 * 4)
        check(throwsError(raw(22, [0, 0, 0, 1, 1, 1, 0, 1, 0, 0, 0, 0] + big), .badValue(type: 22)), "cursor over 256 is refused")

        // Split at every byte, and byte by byte.
        let all = samples.reduce(Data()) { $0 + LinkCodec.encode($1) }
        for cut in 0...all.count {
            var dec = LinkDecoder()
            let out = try dec.feed(all.prefix(cut)) + dec.feed(all.suffix(from: cut))
            check(out == samples, "split at \(cut)")
        }
        var dec = LinkDecoder()
        var got: [LinkMessage] = []
        for b in all { got += try dec.feed(Data([b])) }
        check(got == samples, "byte by byte")

        // Joined input, and a slice with a non-zero start index.
        check(try decodeAll(all) == samples, "coalesced")
        let sliced = (Data([9, 9, 9]) + all).dropFirst(3)
        check(try decodeAll(sliced) == samples, "slice")

        // Bad input throws.
        check(throwsError(raw(0, []), .unknownType(0)), "unknown 0")
        check(throwsError(raw(99, [1]), .unknownType(99)), "unknown 99")
        check(throwsError(Data([2, 0xFF, 0xFF, 0xFF, 0xFF]), .payloadTooLarge(Int(UInt32.max))), "huge length")
        check(throwsError(Data([19]) + Data([0x00, 0x80, 0x00, 0x01]), .payloadTooLarge(LinkCodec.maxPayload + 1)), "cap + 1")
        check(!throwsError(Data([19, 0x00, 0x80, 0x00, 0x00])), "cap itself waits for data") // 8 MB is allowed
        check(throwsError(raw(2, [1, 2, 3]), .badPayloadSize(type: 2)), "short touch")
        check(throwsError(raw(2, [1, 2, 3, 4, 5, 6, 7]), .badPayloadSize(type: 2)), "long touch")
        check(throwsError(raw(3, [1]), .badPayloadSize(type: 3)), "touchFrame with payload")
        check(throwsError(raw(1, Array(repeating: 0, count: 14))), "short hello")
        check(throwsError(raw(20, [9]), .badValue(type: 20)), "bad state")
        check(throwsError(raw(32, [0, 0, 0])), "short ping")
        check(throwsError(raw(16, [0, 0, 0, 1, 0, 0, 0, 1, 1, 0, 0, 0, 9, 1]), .badPayloadSize(type: 16)), "parameter set longer than payload")
        check(throwsError(raw(16, [0, 0, 0, 1, 0, 0, 0, 1, 200]), .badValue(type: 16)), "too many parameter sets")
        check(throwsError(raw(16, [0, 0, 0, 1, 0, 0, 0, 1, 0, 5]), .badPayloadSize(type: 16)), "trailing bytes")
        check(throwsError(raw(17, [0, 0, 0, 0])), "short video frame")

        // A decoder stays failed, and bad bytes after good messages still deliver none from the failed feed.
        var bad = LinkDecoder()
        do { _ = try bad.feed(raw(99, [])); check(false, "should throw") } catch {}
        check((try? bad.feed(LinkCodec.encode(.touchFrame))) == nil, "failed decoder stays failed")

        // Hostile input: random bytes never crash.
        var g = SystemRandomNumberGenerator()
        for _ in 0..<20000 {
            let n = Int.random(in: 0...64, using: &g)
            var d = Data((0..<n).map { _ in UInt8.random(in: 0...255, using: &g) })
            if n > 0, Bool.random(using: &g) { d[0] = UInt8.random(in: 1...20, using: &g) }
            _ = try? decodeAll(d)
        }

        frameQueue()
        print("link codec tests passed")
    }

    /// The fallback key exchange messages: layout, limits and bad input.
    static func keyExchange() {
        check(LinkCodec.Kind.peerIdentity == 24 && LinkCodec.Kind.fallbackKey == 25, "new kinds follow cursorMove (23), ping stays 32")
        check(LinkCodec.encode(.peerIdentity(deviceID: "ID", name: "Pad")) == Data([24, 0, 0, 0, 7, 2, 0x49, 0x44, 3, 0x50, 0x61, 0x64]), "peerIdentity layout")
        let key = Data(repeating: 1, count: 32)
        check(LinkCodec.encode(.fallbackKey(deviceID: "I", name: "P", key: key)) == Data([25, 0, 0, 0, 36, 1, 0x49, 1, 0x50]) + key, "fallbackKey layout")
        let longName = String(repeating: "\u{E9}", count: 300) // 2 bytes each: cut at a character boundary to 255 bytes
        if case let .peerIdentity(_, name)? = try? decodeAll(LinkCodec.encode(.peerIdentity(deviceID: "ID", name: longName))).first {
            check(name.utf8.count == 254 && name.allSatisfy { $0 == "\u{E9}" }, "long name cut to \(name.utf8.count) bytes")
        } else { check(false, "long name decodes") }
        if case let .peerIdentity(id, _)? = try? decodeAll(LinkCodec.encode(.peerIdentity(deviceID: String(repeating: "x", count: 100), name: "n"))).first {
            check(id.utf8.count == LinkCodec.maxIDBytes, "long id cut to 64 bytes")
        } else { check(false, "long id decodes") }
        check(throwsError(raw(24, [0, 0])), "empty device ID")
        check(throwsError(raw(24, [])), "peerIdentity with no payload")
        check(throwsError(raw(24, [5, 0x41, 0x42])), "ID longer than the payload")
        check(throwsError(raw(24, [1, 0x41, 4, 0x41])), "name longer than the payload")
        check(throwsError(raw(24, [1, 0x41, 0, 9])), "a byte after the name")
        check(throwsError(raw(24, [1, 0xFF, 0])), "ID that is not UTF-8")
        check(throwsError(raw(25, [1, 0x41, 0] + [UInt8](repeating: 1, count: 31))), "key of 31 bytes")
        check(throwsError(raw(25, [1, 0x41, 0] + [UInt8](repeating: 1, count: 33))), "key of 33 bytes")
        check(throwsError(raw(25, [0, 0] + [UInt8](repeating: 1, count: 32))), "fallbackKey with an empty ID")
        check(!throwsError(raw(25, [1, 0x41, 0] + [UInt8](repeating: 1, count: 32))), "fallbackKey with an empty name is fine")
    }

    static func frame(_ pts: UInt64, key: Bool) -> LinkMessage { .videoFrame(ptsNanos: pts, keyframe: key, data: Data([1])) }

    static func frameQueue() {
        var q = FrameQueue()
        check(q.isEmpty && !q.needsKeyframe && q.pop() == nil, "empty")

        // Order of other messages is kept.
        q.push(.state(.running)); q.push(.ping(1)); q.push(.audio(Data([1]))); q.push(.touchFrame)
        check(q.pop() == .state(.running) && q.pop() == .ping(1) && q.pop() == .audio(Data([1])) && q.pop() == .touchFrame, "order")
        check(!q.needsKeyframe, "no drop, no flag")

        // One frame waits at most. A drop breaks the chain: the replacing delta frame is discarded too.
        q.push(frame(1, key: false))
        check(!q.needsKeyframe, "one frame is no drop")
        q.push(frame(2, key: false))
        check(q.isEmpty && q.needsKeyframe, "delta replaces delta: both gone, key frame needed")
        check(q.takeNeedsKeyframe() && !q.needsKeyframe && !q.takeNeedsKeyframe(), "take clears")

        // Delta frames stay discarded after the flag is taken, until a key frame is pushed.
        q.push(frame(3, key: false)); q.push(frame(4, key: false))
        check(q.isEmpty, "deltas discarded while the chain is broken")
        q.push(frame(5, key: true))
        check(q.count == 1 && !q.needsKeyframe, "key frame is queued and clears the flag")
        q.push(frame(6, key: false))
        check(q.needsKeyframe && q.isEmpty, "a delta that replaces a waiting key frame breaks the chain again")
        q.push(frame(7, key: true))
        check(q.pop() == frame(7, key: true) && !q.needsKeyframe, "key frame restores the chain")

        // Once the key frame went out, the next delta frame is sent.
        q.push(frame(8, key: false))
        check(q.pop() == frame(8, key: false) && !q.needsKeyframe, "delta after a good key frame")

        // A key frame that replaces a frame fixes the chain.
        q.push(frame(9, key: false)); q.push(frame(10, key: true))
        check(!q.needsKeyframe && q.pop() == frame(10, key: true), "key replaces delta")

        // A key frame that replaces a key frame keeps the chain.
        q.push(frame(11, key: true)); q.push(frame(12, key: true))
        check(!q.needsKeyframe && q.pop() == frame(12, key: true), "key replaces key")

        // The flag survives until the encoder takes it. Other messages keep their order around discarded frames.
        q.push(frame(13, key: false)); q.push(frame(14, key: false)); q.push(.ping(2)); q.push(frame(15, key: false)); q.push(.ping(3))
        check(q.pop() == .ping(2) && q.pop() == .ping(3) && q.pop() == nil && q.needsKeyframe, "pings pass, deltas are gone")
        _ = q.takeNeedsKeyframe()
        q.push(.state(.paused)); q.push(frame(16, key: true)); q.push(.ping(4)); q.push(frame(17, key: true)); q.push(.ping(5))
        check(q.pop() == .state(.paused) && q.pop() == .ping(4) && q.pop() == .ping(5) && q.pop() == frame(17, key: true) && q.pop() == nil,
              "mixed order: others go before the waiting frame")
        check(!q.needsKeyframe, "key to key is no drop")

        // Input and acks pass a waiting video frame and keep their own order.
        var p = FrameQueue()
        p.push(frame(1, key: true))
        p.push(.touch(slot: 0, phase: 0, x: 1, y: 2)); p.push(.touchFrame); p.push(.videoAck(ptsNanos: 9)); p.push(.touch(slot: 0, phase: 2, x: 0, y: 0))
        check(p.waitingVideoPts == 1 && p.count == 5, "the frame still waits")
        check(p.pop() == .touch(slot: 0, phase: 0, x: 1, y: 2) && p.pop() == .touchFrame && p.pop() == .videoAck(ptsNanos: 9)
              && p.pop() == .touch(slot: 0, phase: 2, x: 0, y: 0) && p.pop() == frame(1, key: true) && p.pop() == nil, "input first, in order, then the frame")

        // A new format drops the waiting frame of the old one, and goes first.
        var f = FrameQueue()
        f.push(frame(1, key: true))
        f.push(.videoFormat(width: 2, height: 2, parameterSets: []))
        check(f.waitingVideoPts == nil && f.droppedVideo == 1 && f.pop() == .videoFormat(width: 2, height: 2, parameterSets: []), "format drops the old frame")
        f.push(frame(2, key: true))
        check(f.pop() == frame(2, key: true), "the new frame follows the format")

        // A burst of cursor moves keeps the newest one, after the image and the other messages that came before it.
        var cq = FrameQueue()
        let img = LinkMessage.cursorImage(serial: 1, width: 1, height: 1, hotX: 0, hotY: 0, bgra: Data([0, 0, 0, 0]))
        cq.push(img)
        for i in 0..<10_000 { cq.push(.cursorMove(x: Int32(i), y: 0, visible: true, serial: 1)) }
        check(cq.count == 2 && cq.droppedCursor == 9_999, "burst of moves: one waits")
        cq.push(.ping(1)); cq.push(frame(1, key: true))
        cq.push(.cursorMove(x: -1, y: -2, visible: false, serial: 1))
        check(cq.pop() == img && cq.pop() == .ping(1) && cq.pop() == .cursorMove(x: -1, y: -2, visible: false, serial: 1)
              && cq.pop() == frame(1, key: true) && cq.pop() == nil, "newest move last among the others, video after")
        cq.push(.cursorMove(x: 1, y: 1, visible: true, serial: 1))
        cq.push(.cursorImage(serial: 2, width: 1, height: 1, hotX: 0, hotY: 0, bgra: Data([1, 1, 1, 1])))
        cq.push(.cursorMove(x: 2, y: 2, visible: true, serial: 2))
        check(cq.count == 2, "an old move is dropped when a newer one follows an image")
        check(cq.pop() == .cursorImage(serial: 2, width: 1, height: 1, hotX: 0, hotY: 0, bgra: Data([1, 1, 1, 1]))
              && cq.pop() == .cursorMove(x: 2, y: 2, visible: true, serial: 2), "the move for serial 2 follows its image")
        check(!cq.needsKeyframe, "cursor moves do not touch the video chain")

        // Many frames: still one waits.
        var many = FrameQueue()
        for i in 0..<1000 { many.push(frame(UInt64(i), key: i == 0)) }
        check(many.isEmpty && many.needsKeyframe, "burst: delta frames after the first drop are all discarded")
        many.push(frame(1000, key: true))
        check(many.count == 1 && !many.needsKeyframe, "burst ends with a key frame")

        // Drops are counted, and the waiting frame is known. A discarded delta asks for a key frame again.
        var d = FrameQueue()
        check(d.droppedVideo == 0 && d.waitingVideoPts == nil, "nothing waits")
        d.push(frame(1, key: true))
        check(d.waitingVideoPts == 1 && d.droppedVideo == 0, "one waits")
        d.push(frame(2, key: false))
        check(d.waitingVideoPts == nil && d.droppedVideo == 2 && d.takeNeedsKeyframe(), "the old frame is dropped, and the delta that broke the chain with it")
        d.push(frame(3, key: false))
        check(d.waitingVideoPts == nil && d.droppedVideo == 3 && d.needsKeyframe, "a delta after the break is discarded and asks for a key frame again")
    }
}
