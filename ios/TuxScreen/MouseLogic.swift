// SPDX-License-Identifier: GPL-2.0-or-later
import Foundation

/// Mouse input as link messages. Moves add up until the next display frame. Each message holds Int16 values,
/// so a larger sum goes out as several messages. A button change goes out at once, after the moves before it.
struct MouseCoalescer {
    /// The mask the phone has now: bit 0 left, 1 right, 2 middle, 3 back, 4 forward.
    private(set) var buttons: UInt8 = 0
    private var x: Float = 0, y: Float = 0
    private var wheel = 0, pan = 0

    var hasPending: Bool { x.rounded() != 0 || y.rounded() != 0 || wheel != 0 || pan != 0 }

    /// Screen units, y down. The part under one whole unit waits for the next move.
    mutating func move(dx: Float, dy: Float) {
        guard dx.isFinite, dy.isFinite else { return }
        x += dx
        y += dy
    }

    /// 1/120 steps, up and right positive.
    mutating func scroll(wheel w: Int, pan p: Int) {
        wheel += w
        pan += p
    }

    mutating func setButtons(_ mask: UInt8) -> [LinkMessage] {
        guard mask != buttons else { return [] }
        let before = flush()
        buttons = mask
        return before + [.mouse(dx: 0, dy: 0, buttons: mask, wheel: 0, pan: 0)]
    }

    mutating func flush() -> [LinkMessage] {
        var ix = Int(x.rounded()), iy = Int(y.rounded())
        x -= Float(ix)
        y -= Float(iy)
        var out: [LinkMessage] = []
        while ix != 0 || iy != 0 || wheel != 0 || pan != 0 {
            let dx = Self.clamp(ix), dy = Self.clamp(iy), w = Self.clamp(wheel), p = Self.clamp(pan)
            ix -= Int(dx)
            iy -= Int(dy)
            wheel -= Int(w)
            pan -= Int(p)
            out.append(.mouse(dx: dx, dy: dy, buttons: buttons, wheel: w, pan: p))
        }
        return out
    }

    /// The pending moves are lost and the buttons count as up. The caller sends the release if it needs one.
    mutating func reset() {
        self = MouseCoalescer()
    }

    private static func clamp(_ v: Int) -> Int16 { Int16(min(max(v, Int(Int16.min)), Int(Int16.max))) }
}

/// Which keys the phone thinks are down, so each key goes once and a release can let go of all of them.
struct KeyState {
    private(set) var held = Set<UInt8>()

    /// True when the key was up: send it.
    mutating func press(_ usage: UInt8) -> Bool { held.insert(usage).inserted }

    /// True when the key was down: send it.
    mutating func release(_ usage: UInt8) -> Bool { held.remove(usage) != nil }

    mutating func releaseAll() -> [UInt8] {
        defer { held.removeAll() }
        return held.sorted()
    }
}

/// GameController's scroll as hi-res wheel units. A copy of Tuxedo's MouseScroll (ios/Tuxedo/MouseScroll.swift),
/// so the guest scrolls the same on either screen. GameController's scroll is a dpad: x first, then y.
struct ScrollConverter {
    static let hiResPerStep: Int32 = 4
    static let defaultScale: Float = 0.3

    let swapsAxes: Bool
    private var lastX: Float = 0, lastY: Float = 0

    init(swapsAxes: Bool = false) { self.swapsAxes = swapsAxes }

    /// Up and right positive, as the phone's `tux_vm_mouse_scroll(horizontal, vertical)`.
    mutating func hiRes(_ first: Float, _ second: Float, scale: Float = ScrollConverter.defaultScale, reverse: Bool = false)
        -> (horizontal: Int32, vertical: Int32) {
        let (x, y) = swapsAxes ? (second, first) : (first, second)
        let xChanged = x != lastX, yChanged = y != lastY
        lastX = x
        lastY = y
        // A Magic Keyboard calls twice for one move, each time with a stale axis: only a changed one counts.
        // A wheel repeats the same value for each notch, so with one axis at rest each call counts.
        let both = x != 0 && y != 0
        let mostlyX = abs(x) > 2 * abs(y), mostlyY = abs(y) > 2 * abs(x)
        let horizontalRaw = (xChanged || !both) && !mostlyY ? x : 0
        let verticalRaw = (yChanged || !both) && !mostlyX ? y : 0
        let way: Int32 = reverse ? -1 : 1
        return (way * Self.amount(horizontalRaw, scale: scale), way * Self.amount(verticalRaw, scale: scale))
    }

    /// In 1/120 notch. A wheel gives whole numbers, one for each notch; a trackpad gives fractions and gets the curve.
    static func amount(_ value: Float, scale: Float) -> Int32 {
        guard value.isFinite, value != 0 else { return 0 }
        if value == value.rounded(), abs(value) <= 10 { return Int32(value) * 120 }
        return units(value, scale: scale) * hiResPerStep
    }

    /// A square root, so a hard flick does not jump a page, capped at 32 steps.
    static func units(_ value: Float, scale: Float) -> Int32 {
        guard value.isFinite else { return 0 }
        let steps = Int32(min(32, (22 * scale * abs(value).squareRoot()).rounded()))
        return value < 0 ? -steps : steps
    }
}

/// Learns the direction iPadOS applies to the wheel. UIKit's pan gesture has the system's direction in it, GameController's raw value has not.
/// The two signs of the same scroll step say whether iPadOS reverses the raw value.
struct ScrollLearner {
    /// Samples further apart than this, or older than this, are not the same step.
    static let window: TimeInterval = 0.15

    /// True: iPadOS reverses the raw value (natural scrolling). nil: not learned yet.
    private(set) var reverse: Bool?
    private var rawSample: (sign: Int, at: TimeInterval)?
    private var panSample: (sign: Int, at: TimeInterval)?

    init(reverse: Bool? = nil) { self.reverse = reverse }

    private static func sign(_ v: Double) -> Int { v > 0 ? 1 : (v < 0 ? -1 : 0) }

    /// GameController's vertical value. Up is positive. Returns the new value when it changed.
    mutating func raw(_ value: Float, at now: TimeInterval) -> Bool? {
        let s = Self.sign(Double(value))
        guard s != 0, value.isFinite else { return nil }
        rawSample = (s, now)
        return compare(now)
    }

    /// UIKit's vertical change of the scroll pan since the last call (y runs down). Returns the new value when it changed.
    mutating func pan(deltaY: Double, at now: TimeInterval) -> Bool? {
        let s = Self.sign(deltaY)
        guard s != 0, deltaY.isFinite else { return nil }
        panSample = (s, now)
        return compare(now)
    }

    private mutating func compare(_ now: TimeInterval) -> Bool? {
        guard let r = rawSample, let p = panSample else { return nil }
        guard now - r.at <= Self.window, now - p.at <= Self.window, abs(r.at - p.at) <= Self.window else { return nil }
        rawSample = nil
        panSample = nil
        // Content moves up (pan y negative) for a raw up step: natural.
        let learned = r.sign * p.sign < 0
        guard learned != reverse else { return nil }
        reverse = learned
        return learned
    }

    /// Forget samples when scrolling stops being tracked.
    mutating func clearSamples() {
        rawSample = nil
        panSample = nil
    }
}
