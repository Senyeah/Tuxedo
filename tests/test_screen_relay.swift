// SPDX-License-Identifier: GPL-2.0-or-later
import Foundation
import CoreGraphics

// The iPad's relay to a display: the target, the sizes, the settings of each target, the displays, the dimming, the trackpad.
@main
struct ScreenRelayTests {
    static func check(_ condition: Bool, _ message: String) {
        guard condition else { fatalError(message) }
    }

    static func main() {
        target()
        fitting()
        hellos()
        helloNeed()
        perTargetSettings()
        displays()
        dimming()
        gain()
        taps()
        hold()
        scrolling()
        reveal()
        cancelling()
        timing()
        print("screen relay: ok")
    }

    static func target() {
        check(RelayLogic.target(displayPresent: true) == .externalDisplay, "a display takes the picture")
        check(RelayLogic.target(displayPresent: false) == .padScreen, "no display: the iPad")
        check(RelayLogic.trackpadMode(target: .externalDisplay, pictureShown: true), "trackpad while the picture is on the display")
        check(!RelayLogic.trackpadMode(target: .externalDisplay, pictureShown: false), "no trackpad while waiting")
        check(!RelayLogic.trackpadMode(target: .padScreen, pictureShown: true), "no trackpad on the iPad's own picture")
        check(RelayLogic.targetText(.padScreen, hello: nil) == "This iPad", "text, iPad")
        check(RelayLogic.targetText(.externalDisplay, hello: (3840, 2160, 2)) == "The display, 3840 x 2160", "text, display")
        check(RelayLogic.targetText(.externalDisplay, hello: nil) == "The display", "text, display before a hello")
    }

    static func fitting() {
        func f(_ w: CGFloat, _ h: CGFloat) -> String { let r = RelayLogic.fitted(pixels: CGSize(width: w, height: h)); return "\(r.width)x\(r.height)" }
        check(f(1920, 1080) == "1920x1080", "1080p as it is")
        check(f(2560, 1440) == "2560x1440", "1440p as it is")
        check(f(3840, 2160) == "3840x2160", "4K as it is")
        check(f(5120, 2880) == "3840x2160", "5K is capped at 4K")
        check(f(7680, 4320) == "3840x2160", "8K is capped at 4K")
        check(f(3840, 2400) == "3456x2160", "16:10 keeps its aspect inside the cap")
        check(f(5120, 1440) == "3840x1080", "ultrawide keeps its aspect inside the cap")
        check(f(1919, 1079) == "1918x1078", "odd pixels become even")
        check(f(2, 2) == "2x2" && f(0, 0) == "2x2" && f(-5, 10) == "2x2", "tiny and bad sizes")
        check(f(1280, 720) == "1280x720", "720p")
        for (w, h) in [(3841.0, 2161.0), (4097.0, 2305.0), (1366.0, 768.0), (2999.0, 1999.0), (5120.0, 2160.0), (3840.0, 2400.0), (8192.0, 4608.0)] {
            let r = RelayLogic.fitted(pixels: CGSize(width: w, height: h))
            check(r.width % 2 == 0 && r.height % 2 == 0 && r.width <= 3840 && r.height <= 2160, "even and inside the cap: \(w)x\(h)")
            // The phone caps the guest at 4K and rounds down to 8: what the iPad asks for is never cut further than that.
            let m = DisplayModePolicy.externalMode(pixels: CGSize(width: Int(r.width), height: Int(r.height)))
            check(m.w <= Int(r.width) && Int(r.width) - m.w < 8 && m.h <= Int(r.height) && Int(r.height) - m.h < 8, "the phone keeps the size: \(w)x\(h) -> \(r.width)x\(r.height) -> \(m.w)x\(m.h)")
        }
        check(DisplayModePolicy.externalCap == RelayLogic.cap, "the iPad's cap is the phone's")
    }

    static func hellos() {
        var s = ScreenSettings()
        let display = ExternalDisplayInfo(pixels: CGSize(width: 3840, height: 2160))
        let pad = CGSize(width: 1133, height: 744)
        var h = RelayLogic.hello(target: .padScreen, settings: s, padArea: pad, padScale: 2, display: display)
        check(h.width == 2266 && h.height == 1488 && h.scale == 2, "iPad hello: native, automatic scale 2 above 1440")
        h = RelayLogic.hello(target: .externalDisplay, settings: s, padArea: pad, padScale: 2, display: display)
        check(h.width == 3840 && h.height == 2160 && h.scale == 2, "display hello: native, automatic scale 2 above 1440")
        h = RelayLogic.hello(target: .externalDisplay, settings: s, padArea: pad, padScale: 2, display: ExternalDisplayInfo(pixels: CGSize(width: 1920, height: 1080)))
        check(h.width == 1920 && h.height == 1080 && h.scale == 1, "1080p display: scale 1")
        h = RelayLogic.hello(target: .externalDisplay, settings: s, padArea: pad, padScale: 2, display: ExternalDisplayInfo(pixels: CGSize(width: 2560, height: 1440)))
        check(h.scale == 1, "1440 pixels on the short side stays at 1 (above 1440 gives 2)")
        h = RelayLogic.hello(target: .externalDisplay, settings: s, padArea: pad, padScale: 2, display: ExternalDisplayInfo(pixels: CGSize(width: 5120, height: 2880)))
        check(h.width == 3840 && h.height == 2160, "5K display: capped")
        s.displayResolution = .half
        s.displayGuestScale = 1.5
        h = RelayLogic.hello(target: .externalDisplay, settings: s, padArea: pad, padScale: 2, display: display)
        check(h.width == 1920 && h.height == 1080 && h.scale == 1.5, "display: 50% and scale 1.5")
        h = RelayLogic.hello(target: .padScreen, settings: s, padArea: pad, padScale: 2, display: display)
        check(h.width == 2266 && h.height == 1488 && h.scale == 2, "the iPad does not take the display's choices")
        s.displayResolution = .threeQuarters
        h = RelayLogic.hello(target: .externalDisplay, settings: s, padArea: pad, padScale: 2, display: ExternalDisplayInfo(pixels: CGSize(width: 1919, height: 1079)))
        check(h.width % 2 == 0 && h.height % 2 == 0, "75% of odd pixels is even")
        h = RelayLogic.hello(target: .externalDisplay, settings: s, padArea: pad, padScale: 2, display: nil)
        check(h.width == RelayLogic.hello(target: .padScreen, settings: s, padArea: pad, padScale: 2, display: nil).width, "display target without a display: the iPad's size")
    }

    static func helloNeed() {
        check(RelayLogic.needsHello(sent: nil, next: (100, 100, 1)), "the first hello")
        check(!RelayLogic.needsHello(sent: (100, 100, 1), next: (100, 100, 1)), "same size and scale: none")
        check(RelayLogic.needsHello(sent: (100, 100, 1), next: (100, 102, 1)), "height changed")
        check(RelayLogic.needsHello(sent: (100, 100, 1), next: (102, 100, 1)), "width changed")
        check(RelayLogic.needsHello(sent: (100, 100, 1), next: (100, 100, 2)), "scale changed")
    }

    static func perTargetSettings() {
        let suite = "tux.screen.relay.test"
        let d = UserDefaults(suiteName: suite)!
        d.removePersistentDomain(forName: suite)
        var s = ScreenSettings.load(d)
        check(s.displayResolution == .native && s.displayGuestScale == nil, "defaults")
        s.resolution = .half
        s.guestScale = 2
        s.displayResolution = .threeQuarters
        s.displayGuestScale = 1.5
        s.save(d)
        let t = ScreenSettings.load(d)
        check(t.resolution == .half && t.guestScale == 2 && t.displayResolution == .threeQuarters && t.displayGuestScale == 1.5, "each target keeps its own")
        check(t.resolution(for: .padScreen) == .half && t.resolution(for: .externalDisplay) == .threeQuarters, "resolution by target")
        check(t.guestScale(for: .padScreen) == 2 && t.guestScale(for: .externalDisplay) == 1.5, "scale by target")
        var u = t
        u.displayGuestScale = nil
        u.save(d)
        check(ScreenSettings.load(d).displayGuestScale == nil && ScreenSettings.load(d).guestScale == 2, "automatic again for the display only")
        d.set(7.0, forKey: ScreenSettings.Key.displayGuestScale)
        d.set(33, forKey: ScreenSettings.Key.displayResolution)
        let v = ScreenSettings.load(d)
        check(v.displayGuestScale == nil && v.displayResolution == .native, "bad stored values are ignored")
        d.removePersistentDomain(forName: suite)
    }

    static func displays() {
        var set = DisplaySet()
        let a = UUID(), b = UUID()
        let one = ExternalDisplayInfo(pixels: CGSize(width: 1920, height: 1080))
        let two = ExternalDisplayInfo(pixels: CGSize(width: 3840, height: 2160))
        check(set.connect(a, one) && set.selectedID == a, "the first display takes the picture")
        check(!set.connect(b, two) && set.selectedID == a && set.count == 2, "a second display gets none")
        check(!set.update(b, one), "a change of the other display is not news")
        check(set.update(a, two) && set.selected == two, "a mode change of the picture's display")
        check(!set.update(a, two), "no change, no news")
        check(!set.update(UUID(), two), "an unknown display")
        check(set.disconnect(a) && set.selectedID == b, "the picture goes to the other display")
        check(set.disconnect(b) && set.selected == nil, "none left")
        check(!set.disconnect(b), "gone twice")
    }

    static func dimming() {
        var d = DimLogic()
        check(d.setEligible(true, now: 100) == nil, "eligible: no action")
        check(d.tick(now: 105) == nil && d.nextWake == 110, "not yet")
        check(d.tick(now: 110) == .dim && d.dimmed && d.nextWake == nil, "dims after 10 s")
        check(d.tick(now: 120) == nil, "once")
        check(d.touch(now: 121) == .restore && !d.dimmed, "a touch restores")
        check(d.touch(now: 122) == nil, "a touch while bright does nothing")
        check(d.tick(now: 131) == nil && d.tick(now: 132) == .dim, "the touch restarts the wait")
        check(d.setEligible(false, now: 140) == .restore && !d.dimmed, "leaving the mode restores")
        check(d.tick(now: 500) == nil && d.nextWake == nil, "no dimming outside the mode")
        check(d.setEligible(false, now: 141) == nil, "off again: nothing")
        _ = d.setEligible(true, now: 200)
        check(d.tick(now: 205) == nil, "entering counts as a touch")
        check(DimLogic.level(original: 0.8) == 0.02 && DimLogic.level(original: 0.01) == 0.01, "never brighter than the owner's level")
    }

    static func gain() {
        check(TrackpadGesture.gain(speed: 0) == TrackpadGesture.minGain && TrackpadGesture.gain(speed: -3) == TrackpadGesture.minGain, "slow")
        check(TrackpadGesture.gain(speed: .nan) == TrackpadGesture.minGain, "not a number")
        check(TrackpadGesture.gain(speed: 100_000) == TrackpadGesture.maxGain, "fast is capped")
        var last: Float = 0
        for v in stride(from: 0, through: 2000, by: 100) {
            let g = TrackpadGesture.gain(speed: Float(v))
            check(g >= last, "the gain only rises with speed")
            last = g
        }
        check(TrackpadGesture.sizeFactor(guest: CGSize(width: 1920, height: 1080)) == 1, "1080p")
        check(TrackpadGesture.sizeFactor(guest: CGSize(width: 3840, height: 2160)) == 2, "4K")
        check(TrackpadGesture.sizeFactor(guest: CGSize(width: 1280, height: 720)) == 1, "720p stays at 1")
        check(TrackpadGesture.sizeFactor(guest: .zero) == 1, "no size")
    }

    static func moves(_ a: [TrackpadGesture.Action]) -> [(Float, Float)] {
        a.compactMap { if case let .move(x, y) = $0 { return (x, y) } else { return nil } }
    }

    static func taps() {
        var g = TrackpadGesture()
        check(g.down(1, at: CGPoint(x: 100, y: 100), now: 0).isEmpty, "down: nothing")
        check(g.up(1, now: 0.1) == [.button(mask: 1, down: true), .button(mask: 1, down: false)], "a quick tap is a left click")
        check(g.down(1, at: .zero, now: 1).isEmpty && g.up(1, now: 1.5).isEmpty, "a slow touch is no click")
        _ = g.down(1, at: .zero, now: 2)
        _ = g.down(2, at: CGPoint(x: 40, y: 0), now: 2.01)
        check(g.up(1, now: 2.1).isEmpty, "one finger up: the gesture goes on")
        check(g.up(2, now: 2.12) == [.button(mask: 2, down: true), .button(mask: 2, down: false)], "a two-finger tap is a right click")
        _ = g.down(1, at: .zero, now: 3)
        let m = g.moved([(1, CGPoint(x: 30, y: 0))], now: 3.05)
        check(moves(m).count == 1 && moves(m)[0].0 > 30 && moves(m)[0].1 == 0, "movement moves the pointer further than the finger")
        check(g.up(1, now: 3.1).isEmpty, "a moved touch is no click")
        _ = g.down(1, at: .zero, now: 4)
        _ = g.moved([(1, CGPoint(x: 5, y: 0))], now: 4.02)
        check(g.up(1, now: 4.1).count == 2, "a small move is still a tap (under 8 points)")
        _ = g.down(1, at: .zero, now: 5)
        check(g.up(1, now: 5.1, cancelled: true).isEmpty, "a cancelled touch is no tap")
        _ = g.down(1, at: .zero, now: 6)
        _ = g.down(2, at: CGPoint(x: 50, y: 0), now: 6.01)
        _ = g.down(3, at: CGPoint(x: 100, y: 0), now: 6.02)
        _ = g.up(1, now: 6.1)
        _ = g.up(2, now: 6.11)
        check(g.up(3, now: 6.12).isEmpty, "three fingers click nothing")
        var h = TrackpadGesture()
        h.config.speed = 2
        h.config.sizeFactor = 2
        var base = TrackpadGesture()
        _ = h.down(1, at: .zero, now: 0)
        _ = base.down(1, at: .zero, now: 0)
        let a = moves(h.moved([(1, CGPoint(x: 10, y: 0))], now: 0.05))[0].0
        let b = moves(base.moved([(1, CGPoint(x: 10, y: 0))], now: 0.05))[0].0
        check(abs(a - b * 4) < 0.001, "pointer speed and size factor multiply the move")
        let y = moves(base.moved([(1, CGPoint(x: 10, y: 10))], now: 0.1))[0]
        check(y.0 == 0 && y.1 > 0, "down on the screen is down in the guest")
        check(moves(base.moved([(9, CGPoint(x: 1, y: 1))], now: 0.2)).isEmpty, "an unknown finger moves nothing")
    }

    static func hold() {
        var g = TrackpadGesture()
        _ = g.down(1, at: .zero, now: 0)
        check(g.nextWake == PadGestureTiming.holdTime, "the hold timer is set")
        check(g.tick(now: 0.3).isEmpty, "too early")
        check(g.tick(now: 0.41) == [.button(mask: 1, down: true)] && g.holding, "a finger that stays put presses the left button")
        check(g.nextWake == nil && g.tick(now: 0.5).isEmpty, "once")
        check(moves(g.moved([(1, CGPoint(x: 50, y: 20))], now: 0.6)).count == 1, "moving drags")
        check(g.up(1, now: 1.0) == [.button(mask: 1, down: false)], "lifting lets go, with no click")
        _ = g.down(1, at: .zero, now: 2)
        _ = g.moved([(1, CGPoint(x: 20, y: 0))], now: 2.1)
        check(g.nextWake == nil && g.tick(now: 3).isEmpty, "moving first: no hold")
        _ = g.up(1, now: 3.1)
        _ = g.down(1, at: .zero, now: 4)
        _ = g.down(2, at: CGPoint(x: 30, y: 0), now: 4.2)
        check(g.nextWake == nil && g.tick(now: 5).isEmpty, "a second finger cancels the hold")
        _ = g.up(2, now: 5.1)
        _ = g.up(1, now: 5.2)
        _ = g.down(1, at: .zero, now: 6)
        _ = g.tick(now: 6.5)
        check(g.holding, "held")
        check(g.down(2, at: CGPoint(x: 30, y: 0), now: 6.6) == [.button(mask: 1, down: false)], "a second finger ends a hold")
        check(!g.holding, "not held")
    }

    static func scrolling() {
        var g = TrackpadGesture()
        _ = g.down(1, at: CGPoint(x: 100, y: 100), now: 0)
        _ = g.down(2, at: CGPoint(x: 140, y: 100), now: 0.01)
        // Both fingers go up the screen by 30 points.
        var out = g.moved([(1, CGPoint(x: 100, y: 70)), (2, CGPoint(x: 140, y: 70))], now: 0.05)
        check(out == [.scroll(wheel: -120, pan: 0)], "natural: fingers up, wheel down by one notch per 30 points, got \(out)")
        check(moves(out).isEmpty, "two fingers do not point")
        g.config.natural = false
        out = g.moved([(1, CGPoint(x: 100, y: 40)), (2, CGPoint(x: 140, y: 40))], now: 0.1)
        check(out == [.scroll(wheel: 120, pan: 0)], "standard: fingers up, wheel up")
        g.config.natural = true
        out = g.moved([(1, CGPoint(x: 70, y: 40)), (2, CGPoint(x: 110, y: 40))], now: 0.15)
        check(out == [.scroll(wheel: 0, pan: 120)], "natural: fingers left, pan right")
        out = g.moved([(1, CGPoint(x: 70, y: 40.1))], now: 0.2)
        check(out.isEmpty, "a tiny move gives no whole unit yet")
        var total = 0
        for i in 1...10 {
            for case let .scroll(w, _) in g.moved([(1, CGPoint(x: 70, y: 40.1 + CGFloat(i) * 0.1))], now: 0.2 + Double(i) * 0.01) { total += w }
        }
        check(total > 0, "the small moves add up")
        out = g.moved([(1, CGPoint(x: 70, y: 100)), (2, CGPoint(x: 110, y: 100))], now: 0.5)
        check(out.count == 1 && { if case let .scroll(w, _) = out[0] { return w > 200 && w < 260 } else { return false } }(), "two fingers down by about 60: about two notches")
        _ = g.up(2, now: 0.6)
        check(moves(g.moved([(1, CGPoint(x: 200, y: 200))], now: 0.7)).isEmpty, "the finger that stays after a two-finger gesture does not point")
        _ = g.up(1, now: 0.8)
        // The next gesture points again.
        _ = g.down(1, at: .zero, now: 2)
        check(moves(g.moved([(1, CGPoint(x: 10, y: 0))], now: 2.05)).count == 1, "a new gesture points")
        var one = TrackpadGesture()
        _ = one.down(1, at: .zero, now: 0)
        _ = one.down(2, at: CGPoint(x: 40, y: 0), now: 0.01)
        check(one.moved([(1, CGPoint(x: 0, y: -60))], now: 0.05) == [.scroll(wheel: -120, pan: 0)], "one finger alone moving 60 counts as 30")
    }

    static func reveal() {
        var g = TrackpadGesture()
        for i in 1...4 { _ = g.down(i, at: CGPoint(x: Double(i) * 50, y: 0), now: 0.01 * Double(i)) }
        for i in 1...3 { check(g.up(i, now: 0.2 + 0.01 * Double(i)).isEmpty, "fingers lift one by one") }
        check(g.up(4, now: 0.25) == [.reveal], "a four-finger tap shows the controls")
        for i in 1...4 { _ = g.down(i, at: CGPoint(x: Double(i) * 50, y: 0), now: 1) }
        for i in 1...3 { _ = g.up(i, now: 1.9) }
        check(g.up(4, now: 2) .isEmpty, "a slow four-finger touch shows nothing")
        for i in 1...4 { _ = g.down(i, at: CGPoint(x: Double(i) * 50, y: 0), now: 3) }
        for i in 1...4 { _ = g.moved([(i, CGPoint(x: Double(i) * 50 + 30, y: 0))], now: 3.1) }
        for i in 1...3 { _ = g.up(i, now: 3.2) }
        check(g.up(4, now: 3.25).isEmpty, "a four-finger swipe shows nothing")
    }

    static func cancelling() {
        var g = TrackpadGesture()
        check(g.cancelAll().isEmpty, "nothing to cancel")
        _ = g.down(1, at: .zero, now: 0)
        _ = g.tick(now: 0.5)
        check(g.holding && g.cancelAll() == [.button(mask: 1, down: false)] && !g.holding && g.fingerCount == 0, "cancelling lets go of a held button")
        check(g.up(1, now: 1).isEmpty, "a late lift after the cancel does nothing")
        _ = g.down(1, at: .zero, now: 2)
        _ = g.cancelAll()
        check(g.nextWake == nil, "the hold timer is gone")
    }

    static func timing() {
        check(PadGestureTiming.holdTime == 0.4 && PadGestureTiming.tapTime == 0.3 && PadGestureTiming.tapDistance == 8, "the phone's numbers")
        check(PadGestureTiming.revealTime == 0.6 && PadGestureTiming.revealDistance == 24, "four-finger tap limits")
    }
}
