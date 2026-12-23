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
        resolution()
        settingsStore()
        sendPlan()
        scrollLearner()
        keyboardPlacement()
        keyText()
        linkStatus()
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
        check(PointerLockRetry.needed(wanted: true, held: false, active: true), "a refused lock is asked for again")
        check(!PointerLockRetry.needed(wanted: true, held: true, active: true) && !PointerLockRetry.needed(wanted: false, held: false, active: true)
              && !PointerLockRetry.needed(wanted: true, held: false, active: false), "no second request for a held, unwanted or background lock")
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

    static func resolution() {
        let p = CGSize(width: 1032, height: 1376)
        let n = ScreenMetrics.pixels(points: p, scale: 2, resolution: .native)
        check(n.width == 2064 && n.height == 2752, "native is the plain size")
        let t = ScreenMetrics.pixels(points: p, scale: 2, resolution: .threeQuarters)
        check(t.width == 1548 && t.height == 2064, "75 percent of an iPad Pro")
        let h = ScreenMetrics.pixels(points: p, scale: 2, resolution: .half)
        check(h.width == 1032 && h.height == 1376, "50 percent")
        let odd = ScreenMetrics.pixels(points: CGSize(width: 1133, height: 744), scale: 2, resolution: .threeQuarters)
        check(odd.width % 2 == 0 && odd.height % 2 == 0 && odd.width == 1700 && odd.height == 1116, "reduced sizes are even: \(odd)")
        let tiny = ScreenMetrics.pixels(points: CGSize(width: 1, height: 1), scale: 1, resolution: .half)
        check(tiny.width == 2 && tiny.height == 2, "never below 2")
        let aspect = Double(t.width) / Double(t.height), want = 2064.0 / 2752
        check(abs(aspect - want) < 0.001, "same aspect")
        check(ResolutionChoice.from(percent: 60) == .native && ResolutionChoice.from(percent: 50) == .half, "unknown percent is native")
        check(GuestScaleChoice.resolve(nil, shortSide: 2064) == 2 && GuestScaleChoice.resolve(nil, shortSide: 1032) == 1, "automatic scale is the phone's old rule")
        check(GuestScaleChoice.resolve(1.5, shortSide: 2064) == 1.5 && GuestScaleChoice.resolve(3, shortSide: 2064) == 2, "a pick wins, a bad pick is ignored")
        var s = ScreenSettings()
        var v = s.helloValues(area: p, screenScale: 2)
        check(v.width == 2064 && v.height == 2752 && v.scale == 2, "default hello")
        s.resolution = .half
        v = s.helloValues(area: p, screenScale: 2)
        check(v.width == 1032 && v.scale == 1, "half resolution, automatic scale drops to 1")
        s.guestScale = 2
        v = s.helloValues(area: p, screenScale: 2)
        check(v.scale == 2, "explicit scale")
    }

    static func settingsStore() {
        let d = UserDefaults(suiteName: "test.screen.settings")!
        d.removePersistentDomain(forName: "test.screen.settings")
        var s = ScreenSettings.load(d)
        check(s == ScreenSettings(), "defaults")
        check(s.sendMouse && s.sendKeyboard && s.pointerSpeed == 1 && s.scrollDirection == .system && s.swapScrollAxes && s.hideKeyboardWithHardware && s.keyboardWish == .phone && s.bitrateMbit == 12 && !s.chroma422 && s.soundOn && s.volume == 1 && s.guestScale == nil, "default values")
        s.sendMouse = false
        s.pointerSpeed = 7
        s.scrollDirection = .standard
        s.swapScrollAxes = false
        s.sendKeyboard = false
        s.keyboardWish = .pad
        s.hideKeyboardWithHardware = false
        s.bitrateMbit = 30
        s.resolution = .threeQuarters
        s.guestScale = 1.5
        s.chroma422 = true
        s.soundOn = false
        s.volume = 0.4
        s.save(d)
        let back = ScreenSettings.load(d)
        check(back.pointerSpeed == 3, "speed is clamped")
        s.pointerSpeed = 3
        check(back == s, "round trip")
        check(d.string(forKey: "screen.keyboardOn") == "ipad" && d.integer(forKey: "screen.resolutionPercent") == 75 && d.double(forKey: "screen.guestScale") == 1.5, "keys")
        s.guestScale = nil
        s.save(d)
        check(d.object(forKey: "screen.guestScale") == nil && ScreenSettings.load(d).guestScale == nil, "automatic scale removes the key")
        d.set(99.0, forKey: "screen.pointerSpeed")
        d.set("sideways", forKey: "screen.scrollDirection")
        d.set(5.0, forKey: "screen.volume")
        let bad = ScreenSettings.load(d)
        check(bad.pointerSpeed == 3 && bad.scrollDirection == .system && bad.volume == 1, "bad values are repaired")
        check(PointerSpeed.clamp(.nan) == 1 && PointerSpeed.clamp(0.01) == 0.25, "speed range")
        check(SoundSettings.gain(on: false, volume: 0.8) == 0 && SoundSettings.gain(on: true, volume: 0.8) == 0.8, "mute gives no gain")
        check(ScrollDirectionChoice.system.reverses(learned: nil) && !ScrollDirectionChoice.system.reverses(learned: false) && ScrollDirectionChoice.system.reverses(learned: true), "system follows the learned value, old way until then")
        check(ScrollDirectionChoice.natural.reverses(learned: false) && !ScrollDirectionChoice.standard.reverses(learned: true), "fixed choices ignore it")
        d.removePersistentDomain(forName: "test.screen.settings")
    }

    static func sendPlan() {
        var s = ScreenSettings()
        s.bitrateMbit = 20
        s.chroma422 = true
        s.keyboardWish = .pad
        let after = SettingsSend.afterHello(s, padHardware: true)
        check(after == [.videoBitrate(bps: 20_000_000), .videoChroma(mode: 1), .keyboardPrefs(wish: 1, hideWithHardware: true, hardware: true)], "messages after hello")
        check(SettingsSend.hello.message(s, padHardware: false) == nil, "hello is made by the model")
        var d = SendDebounce()
        check(d.isEmpty && d.nextDue == nil && d.take(now: 5).isEmpty, "empty")
        d.note(.bitrate, now: 10)
        d.note(.hello, now: 10.1)
        check(d.nextDue == 10.3, "bitrate waits 0.3 s")
        check(d.take(now: 10.29).isEmpty, "not yet")
        d.note(.bitrate, now: 10.25)
        check(d.take(now: 10.4) == [.hello], "a newer change restarts the wait")
        check(d.take(now: 10.56) == [.bitrate], "bitrate is due 0.3 s after its last change")
        d.note(.chroma, now: 20)
        check(d.take(now: 20) == [.chroma], "a switch goes at once")
        d.note(.hello, now: 30)
        d.cancel(.hello)
        check(d.isEmpty, "cancel")
        d.note(.keyboard, now: 1)
        d.clear()
        check(d.isEmpty, "clear")
    }

    static func scrollLearner() {
        var l = ScrollLearner()
        check(l.reverse == nil, "starts unlearned")
        check(l.raw(0, at: 1) == nil && l.pan(deltaY: 0, at: 1) == nil, "zero is ignored")
        check(l.raw(2, at: 1) == nil, "one sample alone learns nothing")
        check(l.pan(deltaY: -12, at: 1.02) == true && l.reverse == true, "up step, content up: natural")
        check(l.raw(1, at: 2) == nil && l.pan(deltaY: -5, at: 2.01) == nil && l.reverse == true, "same answer is no change")
        check(l.pan(deltaY: 8, at: 3) == nil, "the pan may come first")
        check(l.raw(1, at: 3.01) == false && l.reverse == false, "up step, content down: standard")
        check(l.raw(-1, at: 4) == nil, "sample")
        check(l.pan(deltaY: 3, at: 4.5) == nil && l.reverse == false, "stale samples do not count")
        check(l.pan(deltaY: -3, at: 5) == nil, "sample")
        check(l.raw(.nan, at: 5.01) == nil && l.reverse == false, "NaN is ignored")
        check(l.raw(1, at: 6) == nil, "raw")
        l.clearSamples()
        check(l.pan(deltaY: -4, at: 6.01) == nil && l.reverse == false, "cleared samples are gone")
        var k = ScrollLearner(reverse: true)
        check(k.raw(-3, at: 1) == nil && k.pan(deltaY: 9, at: 1.01) == nil && k.reverse == true, "stored value is kept when it agrees")
        check(k.raw(-3, at: 2) == nil && k.pan(deltaY: -9, at: 2.01) == false && k.reverse == false, "a down step with content up is standard")
    }

    static func keyboardPlacement() {
        typealias P = KeyboardPlacement
        var i = P.Inputs()
        check(P.venue(i) == .none, "nothing wanted")
        i.wanted = true
        check(P.venue(i) == .phone, "unlinked: the phone")
        i.wish = .pad
        check(P.venue(i) == .phone, "the wish only counts while linked")
        i.linked = true
        check(P.venue(i) == .pad, "linked and the wish is the iPad")
        i.phoneHardware = true
        check(P.venue(i) == .none, "hardware on the phone hides it")
        i.hideWithHardware = false
        check(P.venue(i) == .pad, "hide setting off: shows")
        i.hideWithHardware = true
        i.phoneHardware = false
        i.padHardware = true
        check(P.venue(i) == .none, "hardware on the iPad hides it")
        i.linked = false
        check(P.venue(i) == .phone, "unlinked: the iPad's keyboard does not count")
        i.linked = true
        i.padHardware = false
        i.wish = .phone
        check(P.venue(i) == .phone, "linked, wish iPhone")
        i.wanted = false
        check(P.venue(i) == .none, "no text wanted")
        check(P.Wish(wire: 1) == .pad && P.Wish(wire: 0) == .phone && P.Wish(wire: 9) == .phone, "wire values")
        check(P.text(i, .none).contains("venue=none") && P.text(i, .none).contains("wish=iphone"), "log text")

        var k = KeyboardIntent()
        k.update(wanted: false, allowed: true)
        check(!k.open, "nothing")
        k.update(wanted: true, allowed: true)
        check(k.open, "the guest wants text: opens")
        k.update(wanted: false, allowed: true)
        check(!k.open, "the guest is done: closes")
        k.toggle()
        check(k.open, "the owner opens it")
        k.update(wanted: true, allowed: true)
        k.update(wanted: false, allowed: true)
        check(k.open, "the owner's keyboard stays when the guest is done")
        k.toggle()
        check(!k.open, "the owner closes it")
        k.update(wanted: true, allowed: true)
        check(k.open, "guest opens again")
        k.hidBySystem()
        check(!k.open, "system hide")
        k.update(wanted: true, allowed: true)
        check(!k.open, "no new request, stays down")
        k.update(wanted: false, allowed: true)
        k.update(wanted: true, allowed: true)
        check(k.open, "a new request opens it")
        k.update(wanted: true, allowed: false)
        check(!k.open, "no longer allowed: closes")
        k.update(wanted: true, allowed: true)
        check(!k.open, "wanted all along: not news when allowed again")
        k.reset()
        check(!k.open, "reset")
    }

    static func keyText() {
        check(KeyText.key(for: "a")! == (0x04, false) && KeyText.key(for: "z")! == (0x1D, false), "letters")
        check(KeyText.key(for: "A")! == (0x04, true), "capital needs shift")
        check(KeyText.key(for: "1")! == (0x1E, false) && KeyText.key(for: "9")! == (0x26, false) && KeyText.key(for: "0")! == (0x27, false), "digits")
        check(KeyText.key(for: "!")! == (0x1E, true) && KeyText.key(for: ")")! == (0x27, true), "shifted digits")
        check(KeyText.key(for: "\n")! == (0x28, false) && KeyText.key(for: " ")! == (0x2C, false) && KeyText.key(for: "\t")! == (0x2B, false), "return, space, tab")
        check(KeyText.key(for: "-")! == (0x2D, false) && KeyText.key(for: "_")! == (0x2D, true) && KeyText.key(for: "\\")! == (0x31, false) && KeyText.key(for: "\"")! == (0x34, true), "punctuation")
        check(KeyText.key(for: "é") == nil && KeyText.key(for: "😀") == nil && KeyText.key(for: "\r\n") == nil, "no key for other text")
    }

    static func linkStatus() {
        check(LinkStatus.signal(inMetrics: "aware signal=-55.0 throughputCeiling=1 capacityRatio=-") == -55, "signal")
        check(LinkStatus.signal(inMetrics: "aware signal=- throughputCeiling=1") == nil && LinkStatus.signal(inMetrics: "aware metrics: no path") == nil, "no signal")
        var st = LinkStatus()
        check(st.lines.first == LinkStatus.Line(title: "Link", value: "Not linked") && st.lines.count == 7, "empty status")
        st = LinkStatus(transport: "Wi-Fi Aware", signalDbm: -61, rttMs: 4.4, fps: 59.6, mbit: 11.96, size: CGSize(width: 2064, height: 2752), colour: "4:2:0 8 bit")
        let v = Dictionary(uniqueKeysWithValues: st.lines.map { ($0.title, $0.value) })
        check(v["Signal strength"] == "-61 dBm" && v["Round trip time"] == "4 ms" && v["Frames per second"] == "60" && v["Bit rate in use"] == "12.0 Mbit/s" && v["Stream size"] == "2064 x 2752" && v["Colour"] == "4:2:0 8 bit", "lines")
        st.signalDbm = nil
        check(st.lines[1].value == "Not reported", "aware without signal")
        st.transport = "Network"
        check(st.lines[1].value == "Not available", "network has no signal")
    }
}
