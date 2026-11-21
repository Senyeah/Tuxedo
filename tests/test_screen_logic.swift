// SPDX-License-Identifier: GPL-2.0-or-later
import Foundation
import CoreGraphics

@main
struct ScreenLogicTests {
    static func check(_ condition: Bool, _ message: String) {
        guard condition else { fatalError(message) }
    }

    static func mouse(_ m: LinkMessage) -> (Int16, Int16, UInt8, Int16, Int16) {
        guard case let .mouse(dx, dy, b, w, p) = m else { fatalError("not a mouse message") }
        return (dx, dy, b, w, p)
    }

    static func main() {
        metrics()
        picture()
        coalescer()
        keys()
        scroll()
        audio()
        pairingFrames()
        keyframes()
        decodeBacklog()
        pictureChoices()
        cursor()
        print("screen logic: ok")
    }

    static func metrics() {
        let p = ScreenMetrics.pixels(points: CGSize(width: 1133, height: 744), scale: 2)
        check(p.width == 2266 && p.height == 1488, "iPad mini 6 landscape")
        let q = ScreenMetrics.pixels(points: CGSize(width: 744, height: 1133), scale: 2)
        check(q.width == 1488 && q.height == 2266, "iPad mini 6 portrait")
        let odd = ScreenMetrics.pixels(points: CGSize(width: 10.3, height: 0), scale: 2)
        check(odd.width == 21 && odd.height == 1, "rounds, and never zero")
        let huge = ScreenMetrics.pixels(points: CGSize(width: .infinity, height: 1e9), scale: 3)
        check(huge.width == 1 && huge.height == UInt32(UInt16.max), "bad sizes stay in range")
    }

    // The video rect is TouchMapping.pictureRect: the same fit the touch fractions use.
    static func picture() {
        let view = CGRect(x: 0, y: 0, width: 1133, height: 744)
        let r = TouchMapping.pictureRect(guest: CGSize(width: 1920, height: 1080), in: view)
        check(abs(r.width - 1133) < 1e-9 && abs(r.height - 1133 * 9.0 / 16) < 1e-9 && abs(r.midY - 372) < 1e-9, "fit by width, bars above and below")
        let corner = TouchMapping.position(CGPoint(x: r.maxX, y: r.maxY), in: r)
        check(corner.x == 32767 && corner.y == 32767, "bottom right of the picture")
        let bar = TouchMapping.position(CGPoint(x: 500, y: 5), in: r)
        check(bar.y == 0, "a point in the bar stays on the edge")
        check(!TouchMapping.startsInside(CGPoint(x: 500, y: 5), r), "a touch that starts in the bar is not sent")
    }

    static func coalescer() {
        var c = MouseCoalescer()
        check(!c.hasPending && c.flush().isEmpty, "empty")
        c.move(dx: 3, dy: -2)
        c.move(dx: 4, dy: 1)
        check(c.hasPending, "pending")
        let a = c.flush()
        check(a.count == 1 && mouse(a[0]) == (7, -1, 0, 0, 0), "moves add up")
        check(!c.hasPending && c.flush().isEmpty, "flush clears")

        // Under one unit waits for the next move.
        c.move(dx: 0.4, dy: 0.4)
        check(!c.hasPending && c.flush().isEmpty, "a fraction is not sent")
        c.move(dx: 0.4, dy: 0.4)
        check(c.hasPending, "two fractions make one unit")
        check(c.flush().map(mouse).first! == (1, 1, 0, 0, 0), "the sum is sent")
        c.move(dx: 0.2, dy: 0.2)
        check(!c.hasPending, "the remainder stays under a unit")

        // More than Int16 goes out as several messages that add up.
        c.move(dx: 70000, dy: -40000)
        let big = c.flush().map(mouse)
        check(big.count == 3, "70000 needs three messages")
        check(big[0].0 == 32767 && big[1].0 == 32767 && big[2].0 == 4466, "dx parts")
        check(big[0].1 == -32768 && big[1].1 == -7232 && big[2].1 == 0, "dy parts")
        check(big.reduce(0) { $0 + Int($1.0) } == 70000 && big.reduce(0) { $0 + Int($1.1) } == -40000, "sums are exact")

        // Wheel and pan keep their signs and split the same way.
        c.scroll(wheel: -120, pan: 240)
        c.scroll(wheel: -8, pan: 0)
        let w = c.flush().map(mouse)
        check(w.count == 1 && w[0].3 == -128 && w[0].4 == 240, "scroll adds up")
        c.scroll(wheel: 40000, pan: 0)
        let ww = c.flush().map(mouse)
        check(ww.count == 2 && ww[0].3 == 32767 && ww[1].3 == 7233, "wheel splits")

        // A button change flushes the moves before it, with the old mask.
        c.move(dx: 5, dy: 0)
        let press = c.setButtons(0b001)
        check(press.count == 2 && mouse(press[0]) == (5, 0, 0, 0, 0) && mouse(press[1]) == (0, 0, 1, 0, 0), "press after the move")
        check(c.setButtons(0b001).isEmpty, "no change, no message")
        c.move(dx: 2, dy: 2)
        check(mouse(c.flush()[0]) == (2, 2, 1, 0, 0), "moves carry the mask")
        let two = c.setButtons(0b10101)
        check(two.count == 1 && mouse(two[0]).2 == 0b10101, "the whole mask is sent")
        c.reset()
        check(c.buttons == 0 && !c.hasPending, "reset")
        c.move(dx: .nan, dy: .infinity)
        check(!c.hasPending, "bad numbers are ignored")
    }

    static func keys() {
        var k = KeyState()
        check(k.press(4) && !k.press(4), "a repeat is not sent")
        check(k.press(0xE1), "shift")
        check(k.release(4) && !k.release(4), "one release")
        check(k.press(5) && k.press(6), "more keys")
        check(k.releaseAll() == [5, 6, 0xE1] && k.held.isEmpty, "release all, in order")
        check(k.releaseAll().isEmpty, "nothing left")
    }

    static func scroll() {
        var s = ScrollConverter()
        let (h, v) = s.hiRes(0, 1)
        check(h == 0 && v == 4 * ScrollConverter.units(1, scale: 0.3), "up is positive")
        var r = ScrollConverter()
        let back = r.hiRes(0, 1, reverse: true)
        check(back.vertical == -v, "reverse flips")
        var sw = ScrollConverter(swapsAxes: true)
        let swapped = sw.hiRes(1, 0)
        check(swapped.vertical == v && swapped.horizontal == 0, "swapped axes")
        var stale = ScrollConverter()
        _ = stale.hiRes(0, 1)
        let again = stale.hiRes(1, 1) // x changed, y did not
        check(again.vertical == 0 && again.horizontal != 0, "a stale axis counts as no move")
        check(ScrollConverter.units(.nan, scale: 1) == 0 && ScrollConverter.units(1e9, scale: 1) == 32, "cap")
    }

    static func audio() {
        // 48 kHz stereo: 60 ms is 2880 frames, 200 ms is 9600 frames. One 10 ms chunk is 480 frames, 1920 bytes.
        func chunk(_ frames: Int) -> Data { Data(repeating: 1, count: frames * 4) }
        var b = AudioBacklog(rate: 48000, channels: 2)
        check(b.targetFrames == 2880 && b.maxFrames == 9600, "limits")
        check(b.next() == nil, "nothing to play")
        for _ in 0..<6 { check(b.push(chunk(480)) == 0, "no drop") }
        var given = 0
        while let c = b.next() { given += c.frames }
        check(given == 2880 && b.scheduledFrames == 2880 && b.waitingFrames == 0, "60 ms goes to the player")
        for _ in 0..<5 { _ = b.push(chunk(480)) }
        check(b.next() == nil && b.waitingFrames == 2400, "the player is full: the rest waits")
        b.played(480)
        check(b.next()?.frames == 480, "a finished chunk lets the next one go")

        // Past 200 ms in all (player and queue), the oldest in the queue go.
        var d = AudioBacklog(rate: 48000, channels: 2)
        var dropped = 0
        for _ in 0..<20 { dropped += d.push(chunk(480)) }
        check(dropped == 0 && d.waitingFrames == 9600, "exactly 200 ms stays")
        check(d.push(chunk(480)) == 1 && d.waitingFrames == 9600, "one more: the oldest goes")
        var e = AudioBacklog(rate: 48000, channels: 2)
        while e.push(chunk(480)) == 0, e.waitingFrames < 2880 {}
        while e.next() != nil {}
        var gone = 0
        for _ in 0..<30 { gone += e.push(chunk(480)) }
        check(e.scheduledFrames + e.waitingFrames <= 9600 && gone > 0, "the player's share counts too")
        // The newest sound is kept.
        var f = AudioBacklog(rate: 100, channels: 1) // 60 ms = 6 frames, 200 ms = 20 frames
        for i in 0..<30 { f.push(Data(repeating: UInt8(i), count: 2 * 5)) }
        var firstByte: UInt8?
        if let c = f.next() { firstByte = c.data.first }
        check(firstByte == 26, "kept the newest four chunks: 26...29 (got \(String(describing: firstByte)))")
        // Underrun just goes on. A short tail is cut. Mono counts 2 bytes a frame.
        var g = AudioBacklog(rate: 48000, channels: 1)
        g.push(Data(repeating: 0, count: 7))
        check(g.waitingFrames == 3, "7 bytes of mono s16 is 3 frames")
        g.push(Data(repeating: 0, count: 1))
        check(g.waitingFrames == 3, "less than a frame is dropped")
        g.played(1_000_000)
        check(g.scheduledFrames == 0, "played never goes below zero")
        g.reset()
        check(g.waitingFrames == 0 && g.next() == nil, "reset")
    }

    static func pairingFrames() {
        check(PairingVerdictFrame.frame(.accepted) == Data([3, 0]), "accepted is 03 00")
        check(PairingVerdictFrame.frame(.rejected) == Data([4, 0]), "rejected is 04 00")
        let commit = Data([1, 32]) + Data(repeating: 0xAA, count: 32)
        let reveal = Data([2, 32]) + Data(repeating: 0xBB, count: 32)

        var s = PairingStream()
        let first = s.feed(commit + reveal)
        check(first.machine == commit + reveal && first.verdict == nil, "key frames go to the machine")
        let acc = s.feed(Data([3, 0]))
        check(acc.verdict == .accepted && acc.machine.isEmpty && !acc.malformed, "accepted")
        check(s.feed(commit) == PairingStream.Output(), "nothing after a verdict")

        // Bytes split anywhere, and a verdict in the same read as the key exchange.
        var t = PairingStream()
        var machine = Data()
        var verdict: PairingVerdict?
        for byte in (commit + reveal + Data([4, 0])) {
            let o = t.feed(Data([byte]))
            machine += o.machine
            if let v = o.verdict { verdict = v }
        }
        check(machine == commit + reveal && verdict == .rejected, "one byte at a time")
        var u = PairingStream()
        let joined = u.feed(commit + reveal + Data([3, 0]))
        check(joined.machine == commit + reveal && joined.verdict == .accepted, "joined input")

        // A verdict with a payload is wrong. An unknown kind goes to the machine, which refuses it.
        var m = PairingStream()
        check(m.feed(Data([3, 1, 9])).malformed, "payload on a verdict")
        var n = PairingStream()
        check(n.feed(Data([9, 1, 9])).machine == Data([9, 1, 9]), "unknown kind goes on")
        var half = PairingStream()
        check(half.feed(Data([1])) == PairingStream.Output() && half.feed(Data([32])).machine.isEmpty, "a part of a frame waits")

        // Frame 5: the screen's device ID and name, UTF-8, "<id>\n<name>", 255 bytes at most.
        let f = PairingIdentityFrame.frame(deviceID: "ID-1", name: "Kitchen iPad")
        check(f == Data([5, 17]) + Data("ID-1\nKitchen iPad".utf8), "identity frame bytes")
        check(PairingIdentityFrame.parse(f.dropFirst(2)) == PairingIdentity(deviceID: "ID-1", name: "Kitchen iPad"), "identity parse")
        let long = PairingIdentityFrame.frame(deviceID: String(repeating: "A", count: 36), name: String(repeating: "\u{1F600}", count: 100))
        check(long.count - 2 <= 255 && Int(long[1]) == long.count - 2, "long name is cut to 255 bytes")
        check(PairingIdentityFrame.parse(long.dropFirst(2))?.name.allSatisfy { $0 == "\u{1F600}" } == true, "cut at a character boundary")
        check(PairingIdentityFrame.parse(Data("no newline".utf8)) == nil && PairingIdentityFrame.parse(Data("\nname".utf8)) == nil, "bad identity payloads")
        check(PairingIdentityFrame.parse(Data("ID\n".utf8)) == PairingIdentity(deviceID: "ID", name: ""), "empty name is allowed")
        check(PairingIdentityFrame.parse(Data("ID\nline\nbreak".utf8))?.name == "line\nbreak", "split at the first newline")

        // Phone side: key frames to the machine, frame 5 apart, any split.
        var ps = PairingPhoneStream()
        var pm = Data()
        var pid: PairingIdentity?
        for byte in (commit + reveal + f) {
            let o = ps.feed(Data([byte]))
            pm += o.machine
            if let i = o.identity { pid = i }
        }
        check(pm == commit + reveal && pid?.deviceID == "ID-1" && pid?.name == "Kitchen iPad", "phone stream splits the frames")
        check(ps.feed(f).malformed, "a second identity frame is malformed")
        var pb = PairingPhoneStream()
        check(pb.feed(Data([5, 3]) + Data("abc".utf8)).malformed, "identity without newline is malformed")
        check(pb.feed(commit) == PairingPhoneStream.Output(), "nothing after malformed")
    }

    static func keyframes() {
        var g = KeyframeGate()
        check(g.isWaiting, "waits for a key frame at the start")
        check(g.frame(keyframe: false, now: 0) == .drop(request: true), "first delta frame: ask")
        check(g.frame(keyframe: false, now: 0.5) == .drop(request: false), "no second ask within 1 s")
        check(g.frame(keyframe: false, now: 1.2) == .drop(request: true), "ask again after 1 s")
        check(g.frame(keyframe: true, now: 1.3) == .enqueue && !g.isWaiting, "a key frame starts the picture")
        check(g.frame(keyframe: false, now: 1.4) == .enqueue, "delta frames follow")
        g.reset()
        check(g.frame(keyframe: false, now: 2) == .drop(request: true), "a new format asks again at once")
    }

    static func decodeBacklog() {
        check(DecodeBacklog.decide(keyframe: false, pending: 0) == .accept && DecodeBacklog.decide(keyframe: true, pending: 0) == .accept, "empty queue accepts")
        let n = DecodeBacklog.maxPending
        check(DecodeBacklog.decide(keyframe: false, pending: n - 1) == .accept, "just below the limit accepts a delta frame")
        check(DecodeBacklog.decide(keyframe: false, pending: n) == .overflow, "at the limit a delta frame overflows")
        check(DecodeBacklog.decide(keyframe: false, pending: n + 5) == .overflow, "well past the limit too")
        check(DecodeBacklog.decide(keyframe: true, pending: n) == .acceptSkippingOlder, "a key frame while behind skips the older frames")
        check(DecodeBacklog.decide(keyframe: true, pending: n - 1) == .accept, "a key frame below the limit just queues")

        // The sequence the output follows: overflow drops the queue and waits for a key frame through the gate.
        var gate = KeyframeGate()
        _ = gate.frame(keyframe: true, now: 0)
        var pending = DecodeBacklog.maxPending // the decoder is behind
        var asked = 0
        var decoded: [Int] = []
        for i in 0..<6 {
            let key = i == 5
            switch DecodeBacklog.decide(keyframe: key, pending: pending) {
            case .accept: break
            case .acceptSkippingOlder: pending = 0
            case .overflow: pending = 0; gate.reset()
            }
            switch gate.frame(keyframe: key, now: Double(i) * 0.016) {
            case .drop(let request): if request { asked += 1 }
            case .enqueue: decoded.append(i)
            }
        }
        check(decoded == [5], "only the key frame is decoded after the overflow: \(decoded)")
        check(asked == 1, "one key frame request for the whole overflow: \(asked)")
        check(!gate.isWaiting, "the key frame resumes the picture")
    }

    static func pictureChoices() {
        check(BitrateChoice.choices == [4, 8, 12, 20, 30, 40] && BitrateChoice.defaultMbit == 12, "choices and default")
        check(BitrateChoice.clamp(0) == 4 && BitrateChoice.clamp(100) == 40 && BitrateChoice.clamp(12) == 12 && BitrateChoice.clamp(-5) == 4, "clamp")
        check(BitrateChoice.clamp(10) == 8 && BitrateChoice.clamp(16) == 12 && BitrateChoice.clamp(17) == 20 && BitrateChoice.clamp(25) == 20 && BitrateChoice.clamp(26) == 30, "nearest, ties low")
        check(BitrateChoice.bps(12) == 12_000_000 && BitrateChoice.bps(40) == 40_000_000 && BitrateChoice.bps(13) == 12_000_000, "bit/s")
        let d = UserDefaults(suiteName: "tuxscreen.test.\(UUID().uuidString)")!
        check(BitrateChoice.load(d) == 12, "default when nothing is stored")
        BitrateChoice.save(30, d)
        check(BitrateChoice.load(d) == 30 && d.integer(forKey: BitrateChoice.defaultsKey) == 30, "stored and read")
        d.set(999, forKey: BitrateChoice.defaultsKey)
        check(BitrateChoice.load(d) == 40, "a stored value out of range is clamped")
        BitrateChoice.save(5, d)
        check(d.integer(forKey: BitrateChoice.defaultsKey) == 4, "save clamps")

        check(PictureInset.load(d) == PictureInset.defaultPoints && PictureInset.defaultPoints == 0, "inset default is none")
        check(ScreenMetrics.pixels(points: PictureInset.area(in: CGSize(width: 1133, height: 744), inset: PictureInset.load(d)).size, scale: 2) == (2266, 1488), "hello size is the full window")
        let win = CGSize(width: 1133, height: 744)
        check(TouchCorner.isNear(CGPoint(x: 5, y: 5), in: win) && TouchCorner.isNear(CGPoint(x: 1130, y: 740), in: win) && TouchCorner.isNear(CGPoint(x: 1133 - 40, y: 40), in: win), "near a corner")
        check(!TouchCorner.isNear(CGPoint(x: 60, y: 60), in: win) && !TouchCorner.isNear(CGPoint(x: 566, y: 372), in: win) && !TouchCorner.isNear(CGPoint(x: 5, y: 372), in: win), "not near a corner")
        d.set(-3.0, forKey: PictureInset.defaultsKey)
        check(PictureInset.load(d) == 0, "negative inset is zero")
        d.set(500.0, forKey: PictureInset.defaultsKey)
        check(PictureInset.load(d) == PictureInset.maxPoints, "huge inset is capped")
        check(PictureInset.area(in: CGSize(width: 1000, height: 600), inset: 16) == CGRect(x: 16, y: 16, width: 968, height: 568), "inset area")
        check(PictureInset.area(in: CGSize(width: 1000, height: 600), inset: 0) == CGRect(x: 0, y: 0, width: 1000, height: 600), "no inset")
        check(PictureInset.area(in: CGSize(width: 40, height: 40), inset: 16) == CGRect(x: 10, y: 10, width: 20, height: 20), "the margin shrinks in a tiny window")
        check(WindowFit.fillsScreen(window: CGSize(width: 1133, height: 744), screen: CGSize(width: 1133, height: 744))
              && WindowFit.fillsScreen(window: CGSize(width: 1132.5, height: 744), screen: CGSize(width: 1133, height: 744))
              && !WindowFit.fillsScreen(window: CGSize(width: 1000, height: 744), screen: CGSize(width: 1133, height: 744)), "window fit")
    }

    static func cursor() {
        let scan = CGSize(width: 1000, height: 500)
        let half = CGRect(x: 0, y: 0, width: 500, height: 250)
        check(CursorMapping.frame(x: 100, y: 50, width: 24, height: 24, scanout: scan, picture: half, screenScale: 1) == CGRect(x: 50, y: 25, width: 12, height: 12), "origin and size scale with the picture")
        check(CursorMapping.frame(x: 0, y: 0, width: 10, height: 10, scanout: scan, picture: CGRect(x: 10, y: 20, width: 1000, height: 500), screenScale: 2) == CGRect(x: 10, y: 20, width: 10, height: 10), "picture offset, 1:1")
        check(CursorMapping.frame(x: -4, y: -8, width: 8, height: 8, scanout: scan, picture: CGRect(x: 10, y: 20, width: 500, height: 250), screenScale: 2) == CGRect(x: 8, y: 16, width: 4, height: 4), "a cursor off the top left maps outside the picture")
        check(CursorMapping.frame(x: 1, y: 0, width: 4, height: 4, scanout: scan, picture: CGRect(x: 10, y: 20, width: 500, height: 250), screenScale: 2)?.minX == 10.5, "snapped to a device pixel, not a point")
        check(CursorMapping.frame(x: 1, y: 0, width: 4, height: 4, scanout: scan, picture: CGRect(x: 10, y: 20, width: 500, height: 250), screenScale: 1)?.minX == 11, "snapped to a point at scale 1")
        check(CursorMapping.frame(x: 5, y: 5, width: 4, height: 4, scanout: .zero, picture: half, screenScale: 2) == nil, "no scanout size")
        check(CursorMapping.frame(x: 5, y: 5, width: 4, height: 4, scanout: scan, picture: .zero, screenScale: 2) == nil, "no picture")
        check(CursorMapping.frame(x: 5, y: 5, width: 0, height: 4, scanout: scan, picture: half, screenScale: 2) == nil, "no image")
        let f = CGRect(x: 0, y: 0, width: 12, height: 12)
        check(CursorMapping.usesNearest(frame: f, imageWidth: 24, screenScale: 2), "one image pixel per device pixel: nearest")
        check(!CursorMapping.usesNearest(frame: f, imageWidth: 24, screenScale: 1), "shrunk: linear")
        check(CursorMapping.usesNearest(frame: CGRect(x: 0, y: 0, width: 48, height: 48), imageWidth: 24, screenScale: 1), "twice as big: nearest")
        check(!CursorMapping.usesNearest(frame: CGRect(x: 0, y: 0, width: 36, height: 36), imageWidth: 24, screenScale: 1), "1.5 times: linear")
        check(!CursorMapping.usesNearest(frame: f, imageWidth: 0, screenScale: 2), "no image")
    }
}
