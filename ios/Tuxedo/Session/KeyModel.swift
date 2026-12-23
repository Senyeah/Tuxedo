// SPDX-License-Identifier: GPL-2.0-or-later
import Foundation
import CoreGraphics

/// The pure part of the key row: the modifiers, the arrow pad, the page of other keys and the console's bytes.

/// Linux input event codes (linux/input-event-codes.h).
enum LinuxKey {
    static let esc: UInt16 = 1, tab: UInt16 = 15, ctrl: UInt16 = 29, shift: UInt16 = 42, alt: UInt16 = 56
    static let f1: UInt16 = 59, f11: UInt16 = 87, f12: UInt16 = 88
    static let home: UInt16 = 102, up: UInt16 = 103, pageUp: UInt16 = 104, left: UInt16 = 105, right: UInt16 = 106
    static let end: UInt16 = 107, down: UInt16 = 108, pageDown: UInt16 = 109, insert: UInt16 = 110, delete: UInt16 = 111
    static let superKey: UInt16 = 125

    /// F1 to F12: the codes have a gap after F10.
    static func function(_ n: Int) -> UInt16 { n <= 10 ? f1 + UInt16(n - 1) : (n == 11 ? f11 : f12) }
}

/// A tap holds a modifier for the next key; a second tap soon after locks it until the next tap.
struct ModifierLatch: Equatable {
    enum Hold: Equatable { case once, locked }
    enum Change: Equatable { case press, release, none }

    static let doubleTap: TimeInterval = 0.4
    private(set) var held: [UInt16: Hold] = [:]
    private var tapped: [UInt16: TimeInterval] = [:]

    mutating func tap(_ code: UInt16, at now: TimeInterval) -> Change {
        switch held[code] {
        case nil:
            held[code] = .once
            tapped[code] = now
            return .press
        case .once where now - (tapped[code] ?? 0) < Self.doubleTap:
            held[code] = .locked
            return .none
        default:
            held[code] = nil
            return .release
        }
    }

    /// A key or a click used the modifiers: those held once let go.
    mutating func used() -> [UInt16] { release { $0 == .once } }
    mutating func releaseAll() -> [UInt16] { release { _ in true } }

    private mutating func release(_ which: (Hold) -> Bool) -> [UInt16] {
        let codes = held.filter { which($0.value) }.keys.sorted()
        for code in codes { held[code] = nil }
        return codes
    }
}

/// One key for the arrows: a drag moves the cursor, a tap on an edge sends one arrow.
enum ArrowPad {
    enum Direction: CaseIterable {
        case up, down, left, right
        var code: UInt16 {
            switch self {
            case .up: return LinuxKey.up
            case .down: return LinuxKey.down
            case .left: return LinuxKey.left
            case .right: return LinuxKey.right
            }
        }
        var name: String {
            switch self {
            case .up: return "Up"
            case .down: return "Down"
            case .left: return "Left"
            case .right: return "Right"
            }
        }
    }

    /// The finger's travel for one arrow.
    static let step: CGFloat = 16
    /// A finger that stays this far from its start repeats the arrow.
    static let repeatAt: CGFloat = 26

    static func direction(dx: CGFloat, dy: CGFloat) -> Direction {
        abs(dx) >= abs(dy) ? (dx < 0 ? .left : .right) : (dy < 0 ? .up : .down)
    }

    /// The arrow of a tap at `p` on a pad of `size`. nil: the middle.
    static func tap(at p: CGPoint, size: CGSize) -> Direction? {
        guard size.width > 0, size.height > 0 else { return nil }
        let x = p.x / size.width * 2 - 1, y = p.y / size.height * 2 - 1
        return max(abs(x), abs(y)) < 0.2 ? nil : direction(dx: x, dy: y)
    }

    /// The arrows a drag owes: one for each step of travel.
    struct Drag {
        private var anchor = CGSize.zero

        mutating func move(to translation: CGSize) -> [Direction] {
            var out: [Direction] = []
            while true {
                let dx = translation.width - anchor.width, dy = translation.height - anchor.height
                guard max(abs(dx), abs(dy)) >= ArrowPad.step else { return out }
                let d = ArrowPad.direction(dx: dx, dy: dy)
                switch d {
                case .left: anchor.width -= ArrowPad.step
                case .right: anchor.width += ArrowPad.step
                case .up: anchor.height -= ArrowPad.step
                case .down: anchor.height += ArrowPad.step
                }
                out.append(d)
            }
        }
    }
}

/// The keys an iOS keyboard does not have, or hides.
enum FnPage {
    enum Action: Equatable {
        case code(UInt16)
        case text(Character)
        case ctrl(Character)
    }
    struct Key: Equatable {
        var title: String
        var action: Action
        /// What VoiceOver says, where the title is a symbol.
        var name: String
        init(_ title: String, _ action: Action, _ name: String? = nil) { (self.title, self.action, self.name) = (title, action, name ?? title) }
    }

    static let functions = (1...12).map { Key("F\($0)", .code(LinuxKey.function($0))) }
    static let symbols: [Key] = [("|", "Pipe"), ("~", "Tilde"), ("/", "Slash"), ("\\", "Backslash"), ("-", "Hyphen"), ("_", "Underscore"),
                                 ("`", "Backtick"), ("=", "Equals"), ("[", "Left bracket"), ("]", "Right bracket"), ("{", "Left brace"), ("}", "Right brace")]
        .map { Key($0.0, .text(Character($0.0)), $0.1) }
    static let moves = [Key("Home", .code(LinuxKey.home)), Key("End", .code(LinuxKey.end)), Key("PgUp", .code(LinuxKey.pageUp), "Page up"),
                        Key("PgDn", .code(LinuxKey.pageDown), "Page down"), Key("Ins", .code(LinuxKey.insert), "Insert"), Key("Del", .code(LinuxKey.delete), "Delete")]
    static let chords = [Key("Ctrl+C", .ctrl("c"), "Control C"), Key("Ctrl+Z", .ctrl("z"), "Control Z"), Key("Ctrl+D", .ctrl("d"), "Control D")]

    /// The rows of a page `width` points wide: upright six to a row, on its side twelve.
    static func rows(width: CGFloat) -> [[Key]] {
        if width > 600 { return [functions, symbols, moves + chords] }
        func halves(_ k: [Key]) -> [[Key]] { [Array(k.prefix(6)), Array(k.dropFirst(6))] }
        return halves(functions) + halves(symbols) + [moves, chords]
    }

    static let keyHeight: CGFloat = 44, gap: CGFloat = 7, padding: CGFloat = 8

    static func height(width: CGFloat) -> CGFloat {
        let n = CGFloat(rows(width: width).count)
        return n * keyHeight + (n - 1) * gap + 2 * padding
    }
}

/// The key row's keys on the serial console, which takes bytes as an xterm sends them.
enum ConsoleBytes {
    struct Modifiers: Equatable {
        var ctrl = false, alt = false, shift = false
        init(ctrl: Bool = false, alt: Bool = false, shift: Bool = false) { (self.ctrl, self.alt, self.shift) = (ctrl, alt, shift) }
        init(_ held: [UInt16: ModifierLatch.Hold]) {
            self.init(ctrl: held[LinuxKey.ctrl] != nil, alt: held[LinuxKey.alt] != nil, shift: held[LinuxKey.shift] != nil)
        }
        var parameter: Int { 1 + (shift ? 1 : 0) + (alt ? 2 : 0) + (ctrl ? 4 : 0) }
    }

    static func key(_ code: UInt16, _ m: Modifiers = Modifiers(), applicationCursor: Bool = false) -> [UInt8] {
        let esc: UInt8 = 27
        func csi(_ s: String) -> [UInt8] { [esc, UInt8(ascii: "[")] + Array(s.utf8) }
        func letter(_ c: Character, ss3: Bool) -> [UInt8] {
            if m.parameter > 1 { return csi("1;\(m.parameter)\(c)") }
            return ss3 ? [esc, UInt8(ascii: "O")] + Array(String(c).utf8) : csi(String(c))
        }
        func tilde(_ n: Int) -> [UInt8] { csi(m.parameter > 1 ? "\(n);\(m.parameter)~" : "\(n)~") }
        switch code {
        case LinuxKey.esc: return m.alt ? [esc, esc] : [esc]
        case LinuxKey.tab: return m.shift ? csi("Z") : (m.alt ? [esc, 9] : [9])
        case LinuxKey.up: return letter("A", ss3: applicationCursor)
        case LinuxKey.down: return letter("B", ss3: applicationCursor)
        case LinuxKey.right: return letter("C", ss3: applicationCursor)
        case LinuxKey.left: return letter("D", ss3: applicationCursor)
        case LinuxKey.home: return letter("H", ss3: applicationCursor)
        case LinuxKey.end: return letter("F", ss3: applicationCursor)
        case LinuxKey.insert: return tilde(2)
        case LinuxKey.delete: return tilde(3)
        case LinuxKey.pageUp: return tilde(5)
        case LinuxKey.pageDown: return tilde(6)
        case LinuxKey.f1...(LinuxKey.f1 + 3): return letter(["P", "Q", "R", "S"][Int(code - LinuxKey.f1)], ss3: true)
        case (LinuxKey.f1 + 4)...(LinuxKey.f1 + 9): return tilde([15, 17, 18, 19, 20, 21][Int(code - LinuxKey.f1 - 4)])
        case LinuxKey.f11: return tilde(23)
        case LinuxKey.f12: return tilde(24)
        default: return [] // Super has no byte
        }
    }

    /// One typed byte with the modifiers: Ctrl makes its control code, Alt puts Esc in front.
    static func typed(_ byte: UInt8, _ m: Modifiers) -> [UInt8] {
        var b = byte
        if m.ctrl {
            switch byte {
            case UInt8(ascii: "a")...UInt8(ascii: "z"), 0x40...0x5f: b = byte & 0x1f
            case UInt8(ascii: " "): b = 0
            case UInt8(ascii: "/"): b = 0x1f
            default: break
            }
        }
        return m.alt ? [27, b] : [b]
    }
}
