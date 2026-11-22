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
        keyframes()
        decodeBacklog()
        pictureChoices()
        chromaChoice()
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
        check(h == 0 && v == 120, "up is positive, one wheel notch is 120")
        let second = s.hiRes(0, 1)
        check(second.vertical == 120, "the same notch value again still counts")
        let pad = s.hiRes(0, 2.5)
        check(pad.vertical == 4 * ScrollConverter.units(2.5, scale: 0.3), "a trackpad value gets the curve")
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

    static func hex(_ h: String) -> Data {
        var d = Data(), i = h.startIndex
        while i < h.endIndex { let j = h.index(i, offsetBy: 2); d.append(UInt8(h[i..<j], radix: 16)!); i = j }
        return d
    }

    static func chromaChoice() {
        let d = UserDefaults(suiteName: "tuxscreen.test.\(UUID().uuidString)")!
        check(!ChromaChoice.load(d) && ChromaChoice.defaultsKey == "screen.chroma422", "sharper colour is off by default")
        ChromaChoice.save(true, d)
        check(ChromaChoice.load(d) && d.bool(forKey: "screen.chroma422"), "stored and read")
        ChromaChoice.save(false, d)
        check(!ChromaChoice.load(d), "off again")
        check(ChromaChoice.mode(true) == 1 && ChromaChoice.mode(false) == 0, "mode byte")
        // SPS NAL units from the Mac's HEVC encoder (1280x800): Main 4:2:2 10 bit, and the usual Main 4:2:0.
        let sps422 = hex("420101040800000300bd08000003000078b0028080321362057b916544")
        let sps420 = hex("420103016000000300b000000300000300780000a002808032162033b914862e7e13d0bea1bd50feaa08f55413eaaa0af555417eaaaa0cf55554a6a04040407f080410")
        let f422 = HEVCStreamFacts.parse(sps: sps422), f420 = HEVCStreamFacts.parse(sps: sps420)
        check(f422 == HEVCStreamFacts(profile: 4, chromaFormat: 2, bitDepth: 10) && f422!.is422 && f422!.chromaText == "4:2:2", "4:2:2 SPS: \(String(describing: f422))")
        check(f420 == HEVCStreamFacts(profile: 1, chromaFormat: 1, bitDepth: 8) && !f420!.is422 && f420!.chromaText == "4:2:0", "4:2:0 SPS: \(String(describing: f420))")
        check(HEVCStreamFacts.parse(sps: Data()) == nil && HEVCStreamFacts.parse(sps: Data(repeating: 0, count: 40)) == nil, "no SPS, no facts")
        check(HEVCStreamFacts.find(in: [Data([0x40, 1, 1]), sps422, Data([0x44, 1, 0xc0])]) == f422, "the SPS is found among the sets")
        check(HEVCStreamFacts.find(in: [Data([0x40, 1, 1]), Data([0x44, 1, 0xc0])]) == nil, "no SPS among the sets")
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
