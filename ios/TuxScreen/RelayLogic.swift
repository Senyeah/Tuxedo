// SPDX-License-Identifier: GPL-2.0-or-later
import Foundation
import CoreGraphics

/// Where the guest's picture is shown. One guest monitor at all times.
enum PictureTarget: String, Equatable {
    /// This iPad's own screen. The iPad's touch goes to the guest.
    case padScreen
    /// A display on the iPad's USB-C port. This iPad's screen is a trackpad.
    case externalDisplay
}

/// A display on the iPad, as the external scene reports it.
struct ExternalDisplayInfo: Equatable {
    /// The pixels of the current mode.
    var pixels: CGSize
    var nativeScale: CGFloat = 1
    var modes: [CGSize] = []
    var hz = 60

    var text: String { "\(Int(pixels.width))x\(Int(pixels.height)) px, scale \(nativeScale), \(hz) Hz" }
}

/// The displays that are connected. The first one keeps the picture: a second one gets none.
struct DisplaySet {
    private var order: [UUID] = []
    private var infos: [UUID: ExternalDisplayInfo] = [:]

    var selectedID: UUID? { order.first }
    var selected: ExternalDisplayInfo? { order.first.flatMap { infos[$0] } }
    var count: Int { order.count }

    /// True when the picture's display changed.
    mutating func connect(_ id: UUID, _ info: ExternalDisplayInfo) -> Bool {
        let before = selectedID
        if infos[id] == nil { order.append(id) }
        infos[id] = info
        return before != selectedID
    }

    /// True when the picture's display changed in size or mode.
    mutating func update(_ id: UUID, _ info: ExternalDisplayInfo) -> Bool {
        guard infos[id] != nil, infos[id] != info else { return false }
        infos[id] = info
        return id == selectedID
    }

    /// True when the picture's display is another one now, or none.
    mutating func disconnect(_ id: UUID) -> Bool {
        let before = selectedID
        order.removeAll { $0 == id }
        infos[id] = nil
        return before != selectedID
    }
}

enum RelayLogic {
    /// The largest size the phone accepts (DisplayModePolicy.externalCap) and the guest shows.
    static let cap = CGSize(width: 3840, height: 2160)

    /// A display makes the picture go there at once, and its going brings the picture back. The link does not matter.
    static func target(displayPresent: Bool) -> PictureTarget { displayPresent ? .externalDisplay : .padScreen }

    /// The iPad's screen is a trackpad: the picture runs and it is on the display.
    static func trackpadMode(target: PictureTarget, pictureShown: Bool) -> Bool { pictureShown && target == .externalDisplay }

    /// The pixels of a display, inside the cap in the display's own aspect, and even numbers.
    static func fitted(pixels: CGSize, cap: CGSize = RelayLogic.cap) -> (width: UInt32, height: UInt32) {
        guard pixels.width >= 2, pixels.height >= 2, pixels.width.isFinite, pixels.height.isFinite else { return (2, 2) }
        let k = min(1, cap.width / pixels.width, cap.height / pixels.height)
        func even(_ v: CGFloat) -> UInt32 { UInt32(max((v * k / 2).rounded(.down) * 2, 2)) }
        return (even(pixels.width), even(pixels.height))
    }

    /// What `hello` carries: the size and the scale of the guest's screen.
    typealias Hello = (width: UInt32, height: UInt32, scale: Float)

    /// The hello for a target. The display's own pixels at the owner's resolution, else the iPad's picture area.
    static func hello(target: PictureTarget, settings: ScreenSettings, padArea: CGSize, padScale: CGFloat, display: ExternalDisplayInfo?) -> Hello {
        guard target == .externalDisplay, let display else {
            let px = ScreenMetrics.pixels(points: padArea, scale: padScale, resolution: settings.resolution)
            return (px.width, px.height, Float(GuestScaleChoice.resolve(settings.guestScale, shortSide: min(px.width, px.height))))
        }
        let px = ScreenMetrics.scaled(fitted(pixels: display.pixels), resolution: settings.displayResolution)
        return (px.width, px.height, Float(GuestScaleChoice.resolve(settings.displayGuestScale, shortSide: min(px.width, px.height))))
    }

    /// A second hello goes out only when the size or the scale differs from the one the guest has.
    /// A new target with the same values needs none: the guest would not change.
    static func needsHello(sent: Hello?, next: Hello) -> Bool {
        guard let sent else { return true }
        return sent.width != next.width || sent.height != next.height || sent.scale != next.scale
    }

    /// The panel's "Showing on" value.
    static func targetText(_ target: PictureTarget, hello: Hello?) -> String {
        guard target == .externalDisplay else { return "This iPad" }
        guard let hello else { return "The display" }
        return "The display, \(hello.width) x \(hello.height)"
    }
}

extension ScreenMetrics {
    /// A share of a size: rounded to even numbers. Native is the size itself.
    static func scaled(_ native: (width: UInt32, height: UInt32), resolution: ResolutionChoice) -> (width: UInt32, height: UInt32) {
        guard resolution != .native else { return native }
        func part(_ v: UInt32) -> UInt32 {
            let even = (CGFloat(v) * resolution.factor / 2).rounded() * 2
            return UInt32(min(max(even, 2), CGFloat(UInt16.max - 1)))
        }
        return (part(native.width), part(native.height))
    }
}

/// The iPad's screen goes dark after a while without a touch, while it is only a trackpad.
struct DimLogic {
    /// Seconds without a touch before the screen dims.
    static let idleLimit: TimeInterval = 10
    /// The brightness while dimmed, never above the owner's own.
    static let dimmedLevel: CGFloat = 0.02

    enum Action: Equatable { case dim, restore }

    private(set) var dimmed = false
    private(set) var eligible = false
    private var lastTouch: TimeInterval = 0

    /// Dimming is allowed (trackpad mode, app active, nothing open). The start counts as a touch. Leaving it restores.
    mutating func setEligible(_ on: Bool, now: TimeInterval) -> Action? {
        guard on != eligible else { return nil }
        eligible = on
        lastTouch = now
        guard !on, dimmed else { return nil }
        dimmed = false
        return .restore
    }

    mutating func touch(now: TimeInterval) -> Action? {
        lastTouch = now
        guard dimmed else { return nil }
        dimmed = false
        return .restore
    }

    mutating func tick(now: TimeInterval) -> Action? {
        guard eligible, !dimmed, now - lastTouch >= Self.idleLimit else { return nil }
        dimmed = true
        return .dim
    }

    /// The next time `tick` can act, if any.
    var nextWake: TimeInterval? { eligible && !dimmed ? lastTouch + Self.idleLimit : nil }

    /// The brightness to set, from the owner's own.
    static func level(original: CGFloat) -> CGFloat { min(original, dimmedLevel) }
}
