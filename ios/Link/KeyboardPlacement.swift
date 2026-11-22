// SPDX-License-Identifier: GPL-2.0-or-later
import Foundation

/// Where the on-screen keyboard may show while an iPad is linked. Both devices run this with the same inputs.
enum KeyboardPlacement {
    /// The owner's choice, as `keyboardPrefs.wish` sends it.
    enum Wish: UInt8 {
        case phone = 0, pad = 1

        init(wire: UInt8) { self = wire == 1 ? .pad : .phone }
    }

    enum Venue: String, Equatable {
        case none, phone, pad
    }

    struct Inputs: Equatable {
        var linked = false
        var wish = Wish.phone
        var hideWithHardware = true
        var phoneHardware = false
        var padHardware = false
        /// The guest wants text, or the owner asked for the keyboard.
        var wanted = false
    }

    /// The device that shows the keyboard. Unlinked, the phone decides alone: the iPad does not count.
    static func venue(_ i: Inputs) -> Venue {
        guard i.wanted else { return .none }
        let hardware = i.phoneHardware || (i.linked && i.padHardware)
        if i.hideWithHardware, hardware { return .none }
        return i.linked && i.wish == .pad ? .pad : .phone
    }

    /// One line for the log, the same on both devices.
    static func text(_ i: Inputs, _ v: Venue) -> String {
        "venue=\(v.rawValue) linked=\(i.linked) wish=\(i.wish == .pad ? "ipad" : "iphone") hide=\(i.hideWithHardware) phoneHardware=\(i.phoneHardware) padHardware=\(i.padHardware) wanted=\(i.wanted)"
    }
}

/// The iPad's own keyboard state. The guest's wish opens it and closes it again; the owner's button and the system's hide key do too.
struct KeyboardIntent {
    private(set) var open = false
    /// Open because the guest asked: only then does the guest's "hide" close it.
    private var raised = false
    private var lastWanted = false

    /// `wanted`: the phone says the guest wants text. `allowed`: the decision puts the keyboard on this device.
    mutating func update(wanted: Bool, allowed: Bool) {
        defer { lastWanted = wanted }
        guard allowed else {
            if raised { open = false }
            raised = false
            return
        }
        if wanted, !lastWanted {
            guard !open else { return } // the owner opened it: it stays theirs
            open = true
            raised = true
        } else if !wanted, lastWanted, raised {
            open = false
            raised = false
        }
    }

    mutating func toggle() {
        open.toggle()
        raised = false
    }

    /// The system's hide key closed it. It stays down until the guest asks again.
    mutating func hidBySystem() {
        open = false
        raised = false
    }

    mutating func reset() { self = KeyboardIntent() }
}

/// An on-screen keyboard's text as HID key presses (usage page 7). ASCII only: the guest has its own layout.
enum KeyText {
    static let shift: UInt8 = 0xE1
    static let backspace: UInt8 = 0x2A

    private static let plain: [Character: UInt8] = ["-": 0x2D, "=": 0x2E, "[": 0x2F, "]": 0x30, "\\": 0x31, ";": 0x33, "'": 0x34, "`": 0x35, ",": 0x36, ".": 0x37, "/": 0x38]
    private static let shifted: [Character: UInt8] = ["!": 0x1E, "@": 0x1F, "#": 0x20, "$": 0x21, "%": 0x22, "^": 0x23, "&": 0x24, "*": 0x25, "(": 0x26, ")": 0x27,
                                                      "_": 0x2D, "+": 0x2E, "{": 0x2F, "}": 0x30, "|": 0x31, ":": 0x33, "\"": 0x34, "~": 0x35, "<": 0x36, ">": 0x37, "?": 0x38]

    /// The key and whether shift is held for it. nil for a character with no key.
    static func key(for c: Character) -> (usage: UInt8, shift: Bool)? {
        guard c.unicodeScalars.count == 1, let v = c.unicodeScalars.first?.value, v < 128 else { return nil }
        let ch = UInt8(v)
        switch ch {
        case UInt8(ascii: "a")...UInt8(ascii: "z"): return (0x04 + ch - UInt8(ascii: "a"), false)
        case UInt8(ascii: "A")...UInt8(ascii: "Z"): return (0x04 + ch - UInt8(ascii: "A"), true)
        case UInt8(ascii: "1")...UInt8(ascii: "9"): return (0x1E + ch - UInt8(ascii: "1"), false)
        case UInt8(ascii: "0"): return (0x27, false)
        case 10, 13: return (0x28, false)
        case 9: return (0x2B, false)
        case UInt8(ascii: " "): return (0x2C, false)
        default: break
        }
        if let u = plain[c] { return (u, false) }
        if let u = shifted[c] { return (u, true) }
        return nil
    }
}
