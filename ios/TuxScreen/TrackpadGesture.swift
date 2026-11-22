// SPDX-License-Identifier: GPL-2.0-or-later
import Foundation
import CoreGraphics

/// The iPad's screen as a trackpad, from finger events to mouse actions. No UIKit.
/// One finger points. A tap is a left click, two fingers tapping a right click. Two fingers scroll.
/// A finger that stays put presses the left button, and moving then drags. Four fingers tapping show the controls.
/// The times and distances are the phone's pad (PadGestureTiming).
struct TrackpadGesture {
    struct Config: Equatable {
        /// The owner's pointer speed.
        var speed: Float = 1
        /// Fingers up make the content move up, so the wheel goes down (the scroll direction setting).
        var natural = true
        /// More pointer for a larger guest screen, from `sizeFactor(guest:)`.
        var sizeFactor: Float = 1
    }

    enum Action: Equatable {
        /// Guest pixels, y down. Fractions stay for the next move.
        case move(dx: Float, dy: Float)
        /// 1/120 steps, up and right positive.
        case scroll(wheel: Int, pan: Int)
        /// The mask bit of the button: 1 left, 2 right.
        case button(mask: UInt8, down: Bool)
        case reveal
    }

    static let left: UInt8 = 1, right: UInt8 = 2
    /// Pointer per point of finger movement: slow movement is precise, fast movement reaches across the screen.
    static let minGain: Float = 1.2, maxGain: Float = 4
    /// The finger speed, in points per second, from which the gain is the largest.
    static let fastSpeed: Float = 1500
    /// Hi-res wheel units for one point of two-finger movement: about 30 points make a notch.
    static let scrollUnitsPerPoint: Float = 4

    var config = Config()

    private struct Finger {
        var at: CGPoint
        var time: TimeInterval
    }

    private var fingers: [Int: Finger] = [:]
    private var started: TimeInterval = 0
    private var travelled: CGFloat = 0
    private var mostFingers = 0
    /// More than one finger was down in this gesture: the one that stays does not point.
    private var multi = false
    private var holdDeadline: TimeInterval?
    private(set) var holding = false
    private var scrollX: Float = 0, scrollY: Float = 0

    var fingerCount: Int { fingers.count }

    /// The next time `tick` has work, if any.
    var nextWake: TimeInterval? { holdDeadline }

    /// The pointer's gain for a finger speed in points per second.
    static func gain(speed: Float) -> Float {
        guard speed.isFinite, speed > 0 else { return minGain }
        return minGain + (maxGain - minGain) * min(speed / fastSpeed, 1)
    }

    /// 1 up to a guest of 1080 pixels on the short side, up to 2 at 2160: a larger screen needs more pointer for the same hand.
    static func sizeFactor(guest: CGSize) -> Float {
        let short = Float(min(guest.width, guest.height))
        guard short.isFinite, short > 0 else { return 1 }
        return min(max(short / 1080, 1), 2)
    }

    mutating func down(_ id: Int, at p: CGPoint, now: TimeInterval) -> [Action] {
        guard fingers[id] == nil else { return [] }
        if fingers.isEmpty {
            started = now
            travelled = 0
            mostFingers = 0
            multi = false
            holdDeadline = nil
            scrollX = 0
            scrollY = 0
        }
        fingers[id] = Finger(at: p, time: now)
        mostFingers = max(mostFingers, fingers.count)
        if fingers.count >= 2 {
            multi = true
            holdDeadline = nil
            return endHold()
        }
        holdDeadline = now + PadGestureTiming.holdTime
        return []
    }

    /// The fingers that moved in one event, at the event's time.
    mutating func moved(_ samples: [(id: Int, at: CGPoint)], now: TimeInterval) -> [Action] {
        var sum = CGPoint.zero
        var speed: Float = 0
        var any = false
        for s in samples {
            guard let f = fingers[s.id] else { continue }
            let dx = s.at.x - f.at.x, dy = s.at.y - f.at.y
            let dt = Float(max(now - f.time, 1.0 / 240))
            speed = max(speed, Float((dx * dx + dy * dy).squareRoot()) / dt)
            fingers[s.id] = Finger(at: s.at, time: now)
            travelled += abs(dx) + abs(dy)
            sum.x += dx
            sum.y += dy
            any = true
        }
        guard any else { return [] }
        if travelled >= PadGestureTiming.tapDistance, !holding { holdDeadline = nil }
        switch fingers.count {
        case 1 where !multi:
            let g = Self.gain(speed: speed) * config.speed * config.sizeFactor
            return [.move(dx: Float(sum.x) * g, dy: Float(sum.y) * g)]
        case 2:
            // The average of the two, so one finger moving alone counts half.
            let n = CGFloat(fingers.count)
            let sign: Float = config.natural ? 1 : -1
            scrollY += sign * Float(sum.y / n) * Self.scrollUnitsPerPoint
            scrollX += -sign * Float(sum.x / n) * Self.scrollUnitsPerPoint
            let wheel = Int(scrollY.rounded(.towardZero)), pan = Int(scrollX.rounded(.towardZero))
            scrollY -= Float(wheel)
            scrollX -= Float(pan)
            return wheel != 0 || pan != 0 ? [.scroll(wheel: wheel, pan: pan)] : []
        default:
            return []
        }
    }

    /// `cancelled`: the system took the finger. That is never a tap.
    mutating func up(_ id: Int, now: TimeInterval, cancelled: Bool = false) -> [Action] {
        guard fingers.removeValue(forKey: id) != nil else { return [] }
        guard fingers.isEmpty else { return [] } // the gesture goes on
        holdDeadline = nil
        var out = endHold()
        guard !cancelled, out.isEmpty else { return out }
        let quick = now - started < PadGestureTiming.tapTime
        let still = travelled < PadGestureTiming.tapDistance
        if quick && still {
            switch mostFingers {
            case 1: out = [.button(mask: Self.left, down: true), .button(mask: Self.left, down: false)]
            case 2: out = [.button(mask: Self.right, down: true), .button(mask: Self.right, down: false)]
            default: break
            }
        }
        if mostFingers >= 4, travelled < PadGestureTiming.revealDistance, now - started < PadGestureTiming.revealTime { out.append(.reveal) }
        return out
    }

    /// The hold timer: a finger that stayed put presses the left button.
    mutating func tick(now: TimeInterval) -> [Action] {
        guard let d = holdDeadline, now >= d else { return [] }
        holdDeadline = nil
        guard fingers.count == 1, !multi, !holding, travelled < PadGestureTiming.tapDistance else { return [] }
        holding = true
        return [.button(mask: Self.left, down: true)]
    }

    /// Forget every finger (a mode change, the panel opened, the app went away). A held button goes up.
    mutating func cancelAll() -> [Action] {
        fingers = [:]
        holdDeadline = nil
        multi = false
        travelled = 0
        mostFingers = 0
        scrollX = 0
        scrollY = 0
        return endHold()
    }

    private mutating func endHold() -> [Action] {
        guard holding else { return [] }
        holding = false
        return [.button(mask: Self.left, down: false)]
    }
}
