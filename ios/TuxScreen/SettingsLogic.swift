// SPDX-License-Identifier: GPL-2.0-or-later
import Foundation
import CoreGraphics

/// "Resolution": the share of the iPad's native pixels the guest gets, in the same aspect.
enum ResolutionChoice: Int, CaseIterable {
    case native = 100, threeQuarters = 75, half = 50

    var title: String { self == .native ? "Native" : "\(rawValue)%" }
    var factor: CGFloat { CGFloat(rawValue) / 100 }

    static func from(percent: Int) -> ResolutionChoice { ResolutionChoice(rawValue: percent) ?? .native }
}

extension ScreenMetrics {
    /// The pixel size for a resolution choice. Native is the plain size. A smaller one is rounded to even numbers.
    static func pixels(points: CGSize, scale: CGFloat, resolution: ResolutionChoice) -> (width: UInt32, height: UInt32) {
        scaled(pixels(points: points, scale: scale), resolution: resolution)
    }
}

/// "Scale": the guest's UI scale. Without a pick the phone's own rule holds (as before this setting).
enum GuestScaleChoice {
    static let choices: [Double] = [1, 1.5, 2]

    /// The rule the phone used for an external screen: 2 above 1440 pixels on the short side, else 1.
    static func automatic(shortSide: UInt32) -> Double { shortSide > 1440 ? 2 : 1 }

    /// The scale for `hello`: the pick, else the automatic one.
    static func resolve(_ stored: Double?, shortSide: UInt32) -> Double {
        guard let stored, choices.contains(stored) else { return automatic(shortSide: shortSide) }
        return stored
    }
}

/// "Scroll direction". The raw wheel value from GameController has no system direction in it.
enum ScrollDirectionChoice: String, CaseIterable {
    case system, natural, standard

    var title: String {
        switch self {
        case .system: return "Same as iPadOS"
        case .natural: return "Natural"
        case .standard: return "Standard"
        }
    }

    /// Whether the converter reverses the raw value. Natural reverses it. Until iPadOS has shown its direction, "same as iPadOS" keeps the old way.
    func reverses(learned: Bool?) -> Bool {
        switch self {
        case .system: return learned ?? true
        case .natural: return true
        case .standard: return false
        }
    }
}

enum PointerSpeed {
    static let range: ClosedRange<Float> = 0.25...3
    static let normal: Float = 1

    static func clamp(_ v: Float) -> Float { v.isFinite ? min(max(v, range.lowerBound), range.upperBound) : normal }
}

enum SoundSettings {
    /// What the iPad's mixer gets: nothing when muted.
    static func gain(on: Bool, volume: Float) -> Float { on ? clampVolume(volume) : 0 }

    static func clampVolume(_ v: Float) -> Float { v.isFinite ? min(max(v, 0), 1) : 1 }
}

/// What the owner chose, as it is kept in UserDefaults under `screen.*`. The picture quality and colour keys are older ones.
struct ScreenSettings: Equatable {
    var sendMouse = true
    var pointerSpeed = PointerSpeed.normal
    var scrollDirection = ScrollDirectionChoice.system
    /// The wheel comes on the first axis of GameController's scroll, as before this setting.
    var swapScrollAxes = true
    var sendKeyboard = true
    var keyboardWish = KeyboardPlacement.Wish.phone
    var hideKeyboardWithHardware = true
    var bitrateMbit = BitrateChoice.defaultMbit
    var resolution = ResolutionChoice.native
    /// nil: automatic.
    var guestScale: Double?
    /// The same two choices while the picture is on a display: each target keeps its own.
    var displayResolution = ResolutionChoice.native
    var displayGuestScale: Double?
    var chroma422 = false
    var soundOn = true
    var volume: Float = 1

    enum Key {
        static let sendMouse = "screen.sendMouse", pointerSpeed = "screen.pointerSpeed", scrollDirection = "screen.scrollDirection"
        static let swapScrollAxes = "screen.scrollSwapAxes", sendKeyboard = "screen.sendKeyboard", keyboardOn = "screen.keyboardOn"
        static let hideKeyboard = "screen.keyboardHideWithHardware", resolution = "screen.resolutionPercent", guestScale = "screen.guestScale"
        static let soundOn = "screen.soundOn", volume = "screen.volume"
        static let displayResolution = "screen.display.resolutionPercent", displayGuestScale = "screen.display.guestScale"
    }

    static func load(_ d: UserDefaults = .standard) -> ScreenSettings {
        var s = ScreenSettings()
        func bool(_ key: String, _ fallback: Bool) -> Bool { d.object(forKey: key) == nil ? fallback : d.bool(forKey: key) }
        s.sendMouse = bool(Key.sendMouse, true)
        if d.object(forKey: Key.pointerSpeed) != nil { s.pointerSpeed = PointerSpeed.clamp(Float(d.double(forKey: Key.pointerSpeed))) }
        s.scrollDirection = d.string(forKey: Key.scrollDirection).flatMap(ScrollDirectionChoice.init(rawValue:)) ?? .system
        s.swapScrollAxes = bool(Key.swapScrollAxes, true)
        s.sendKeyboard = bool(Key.sendKeyboard, true)
        s.keyboardWish = d.string(forKey: Key.keyboardOn) == "ipad" ? .pad : .phone
        s.hideKeyboardWithHardware = bool(Key.hideKeyboard, true)
        s.bitrateMbit = BitrateChoice.load(d)
        if d.object(forKey: Key.resolution) != nil { s.resolution = .from(percent: d.integer(forKey: Key.resolution)) }
        if d.object(forKey: Key.guestScale) != nil, GuestScaleChoice.choices.contains(d.double(forKey: Key.guestScale)) { s.guestScale = d.double(forKey: Key.guestScale) }
        if d.object(forKey: Key.displayResolution) != nil { s.displayResolution = .from(percent: d.integer(forKey: Key.displayResolution)) }
        if d.object(forKey: Key.displayGuestScale) != nil, GuestScaleChoice.choices.contains(d.double(forKey: Key.displayGuestScale)) { s.displayGuestScale = d.double(forKey: Key.displayGuestScale) }
        s.chroma422 = ChromaChoice.load(d)
        s.soundOn = bool(Key.soundOn, true)
        if d.object(forKey: Key.volume) != nil { s.volume = SoundSettings.clampVolume(Float(d.double(forKey: Key.volume))) }
        return s
    }

    /// Every key is written, so a value that was clamped on load is stored clamped.
    func save(_ d: UserDefaults = .standard) {
        d.set(sendMouse, forKey: Key.sendMouse)
        d.set(Double(PointerSpeed.clamp(pointerSpeed)), forKey: Key.pointerSpeed)
        d.set(scrollDirection.rawValue, forKey: Key.scrollDirection)
        d.set(swapScrollAxes, forKey: Key.swapScrollAxes)
        d.set(sendKeyboard, forKey: Key.sendKeyboard)
        d.set(keyboardWish == .pad ? "ipad" : "iphone", forKey: Key.keyboardOn)
        d.set(hideKeyboardWithHardware, forKey: Key.hideKeyboard)
        BitrateChoice.save(bitrateMbit, d)
        d.set(resolution.rawValue, forKey: Key.resolution)
        if let guestScale { d.set(guestScale, forKey: Key.guestScale) } else { d.removeObject(forKey: Key.guestScale) }
        d.set(displayResolution.rawValue, forKey: Key.displayResolution)
        if let displayGuestScale { d.set(displayGuestScale, forKey: Key.displayGuestScale) } else { d.removeObject(forKey: Key.displayGuestScale) }
        ChromaChoice.save(chroma422, d)
        d.set(soundOn, forKey: Key.soundOn)
        d.set(Double(SoundSettings.clampVolume(volume)), forKey: Key.volume)
    }

    func resolution(for target: PictureTarget) -> ResolutionChoice { target == .externalDisplay ? displayResolution : resolution }
    func guestScale(for target: PictureTarget) -> Double? { target == .externalDisplay ? displayGuestScale : guestScale }

    /// What the guest's screen is: the picture area's pixels at the chosen resolution and the UI scale.
    func helloValues(area: CGSize, screenScale: CGFloat) -> (width: UInt32, height: UInt32, scale: Float) {
        let px = ScreenMetrics.pixels(points: area, scale: screenScale, resolution: resolution)
        return (px.width, px.height, Float(GuestScaleChoice.resolve(guestScale, shortSide: min(px.width, px.height))))
    }
}

/// Which link message a setting needs, and how long to wait after the last change before sending it.
enum SettingsSend: Hashable, CaseIterable {
    case bitrate, chroma, keyboard
    /// `hello` carries the size and the scale.
    case hello

    /// Segments and sliders wait for the owner to stop. A switch goes at once.
    var delay: TimeInterval {
        switch self {
        case .bitrate, .hello: return 0.3
        case .chroma, .keyboard: return 0
        }
    }

    /// The message for a setting. `hello` is made by the model: it needs the window.
    func message(_ s: ScreenSettings, padHardware: Bool) -> LinkMessage? {
        switch self {
        case .bitrate: return .videoBitrate(bps: BitrateChoice.bps(s.bitrateMbit))
        case .chroma: return .videoChroma(mode: ChromaChoice.mode(s.chroma422))
        case .keyboard: return .keyboardPrefs(wish: s.keyboardWish.rawValue, hideWithHardware: s.hideKeyboardWithHardware, hardware: padHardware)
        case .hello: return nil
        }
    }

    /// The messages after `hello`, in this order.
    static func afterHello(_ s: ScreenSettings, padHardware: Bool) -> [LinkMessage] {
        [SettingsSend.bitrate, .chroma, .keyboard].compactMap { $0.message(s, padHardware: padHardware) }
    }
}

/// Collects what waits to be sent. A newer change of the same kind restarts its wait.
struct SendDebounce {
    private var due: [SettingsSend: TimeInterval] = [:]

    var isEmpty: Bool { due.isEmpty }

    /// The next time `take` has work.
    var nextDue: TimeInterval? { due.values.min() }

    mutating func note(_ what: SettingsSend, now: TimeInterval) { due[what] = now + what.delay }

    mutating func cancel(_ what: SettingsSend) { due[what] = nil }

    /// What is due now, in a fixed order.
    mutating func take(now: TimeInterval) -> [SettingsSend] {
        let ready = SettingsSend.allCases.filter { (due[$0] ?? .infinity) <= now }
        for r in ready { due[r] = nil }
        return ready
    }

    mutating func clear() { due = [:] }
}

/// The Link section's lines.
struct LinkStatus: Equatable {
    var transport: String?
    var signalDbm: Double?
    var rttMs: Double?
    var fps: Double?
    var mbit: Double?
    var size: CGSize?
    var colour: String?

    struct Line: Equatable {
        let title: String
        let value: String
    }

    var lines: [Line] {
        [Line(title: "Link", value: transport ?? "Not linked"),
         Line(title: "Signal strength", value: signalDbm.map { String(format: "%.0f dBm", $0) } ?? (transport == "Wi-Fi Aware" ? "Not reported" : "Not available")),
         Line(title: "Round trip time", value: rttMs.map { String(format: "%.0f ms", $0) } ?? "-"),
         Line(title: "Frames per second", value: fps.map { String(format: "%.0f", $0) } ?? "-"),
         Line(title: "Bit rate in use", value: mbit.map { String(format: "%.1f Mbit/s", $0) } ?? "-"),
         Line(title: "Stream size", value: size.map { "\(Int($0.width)) x \(Int($0.height))" } ?? "-"),
         Line(title: "Colour", value: colour ?? "-")]
    }

    /// "aware signal=-55.0 ..." from the Wi-Fi Aware metrics line. nil when the field is "-" or missing.
    static func signal(inMetrics text: String) -> Double? {
        guard let r = text.range(of: "signal=") else { return nil }
        let rest = text[r.upperBound...].prefix { !$0.isWhitespace }
        return Double(rest)
    }
}
