// SPDX-License-Identifier: GPL-2.0-or-later
// The key row's modifiers, arrow pad, page of keys and console bytes (ios/Tuxedo/Session/KeyModel.swift).
import Foundation
import CoreGraphics

nonisolated(unsafe) var failures = 0
func check(_ ok: Bool, _ message: @autoclosure () -> String) {
    if !ok {
        failures += 1
        print("FAIL: \(message())")
    }
}

@main
struct KeyModelTests {
    static func main() {
        // linux/input-event-codes.h
        check(LinuxKey.esc == 1 && LinuxKey.tab == 15 && LinuxKey.ctrl == 29 && LinuxKey.shift == 42 && LinuxKey.alt == 56 && LinuxKey.superKey == 125, "modifiers")
        check((1...12).map(LinuxKey.function) == [59, 60, 61, 62, 63, 64, 65, 66, 67, 68, 87, 88], "F1 to F12")
        check([LinuxKey.home, LinuxKey.up, LinuxKey.pageUp, LinuxKey.left, LinuxKey.right, LinuxKey.end, LinuxKey.down, LinuxKey.pageDown,
               LinuxKey.insert, LinuxKey.delete] == Array(102...111), "the block from Home to Delete")

        var latch = ModifierLatch()
        check(latch.tap(29, at: 0) == .press && latch.held[29] == .once, "a tap holds once")
        check(latch.used() == [29] && latch.held.isEmpty, "the next key lets it go")
        check(latch.tap(29, at: 1) == .press && latch.tap(29, at: 1.2) == .none && latch.held[29] == .locked, "a double tap locks")
        check(latch.used().isEmpty && latch.held[29] == .locked, "a key does not let a locked one go")
        check(latch.tap(29, at: 5) == .release && latch.held.isEmpty, "the next tap lets a locked one go")
        check(latch.tap(56, at: 10) == .press && latch.tap(56, at: 11) == .release, "a slow second tap lets go")
        _ = latch.tap(29, at: 20); _ = latch.tap(29, at: 20.1); _ = latch.tap(125, at: 21)
        check(latch.releaseAll() == [29, 125] && latch.held.isEmpty, "all go with the screen")

        let size = CGSize(width: 44, height: 44)
        check(ArrowPad.tap(at: CGPoint(x: 22, y: 3), size: size) == .up && ArrowPad.tap(at: CGPoint(x: 41, y: 22), size: size) == .right, "tap an edge")
        check(ArrowPad.tap(at: CGPoint(x: 22, y: 42), size: size) == .down && ArrowPad.tap(at: CGPoint(x: 2, y: 25), size: size) == .left, "tap the others")
        check(ArrowPad.tap(at: CGPoint(x: 23, y: 22), size: size) == nil, "the middle sends nothing")
        var drag = ArrowPad.Drag()
        check(drag.move(to: CGSize(width: 10, height: 0)).isEmpty, "a small move sends nothing")
        check(drag.move(to: CGSize(width: 50, height: 4)) == [.right, .right, .right], "one arrow for each step")
        check(drag.move(to: CGSize(width: 50, height: 4)).isEmpty, "no move, no arrow")
        check(drag.move(to: CGSize(width: 48, height: -30)) == [.up], "up")
        check(ArrowPad.Direction.allCases.map(\.code) == [103, 108, 105, 106], "arrow codes")

        check(FnPage.rows(width: 402).map(\.count) == [6, 6, 6, 6, 6, 3], "upright rows")
        check(FnPage.rows(width: 874).map(\.count) == [12, 12, 9], "rows on its side")
        check(FnPage.rows(width: 402).joined().count == FnPage.rows(width: 874).joined().count, "the same keys")
        check(FnPage.height(width: 874) < 200, "the page leaves room on a phone on its side: \(FnPage.height(width: 874))")
        check(FnPage.symbols.map(\.title).joined() == "|~/\\-_`=[]{}", "the symbols of the drawing")
        check(FnPage.moves.map(\.action) == [102, 107, 104, 109, 110, 111].map { .code($0) }, "Home to Delete")
        check(FnPage.chords.map(\.action) == [.ctrl("c"), .ctrl("z"), .ctrl("d")], "chords")

        typealias M = ConsoleBytes.Modifiers
        func text(_ b: [UInt8]) -> String { String(decoding: b, as: UTF8.self) }
        check(ConsoleBytes.key(LinuxKey.esc) == [27] && ConsoleBytes.key(LinuxKey.tab) == [9], "esc, tab")
        check(text(ConsoleBytes.key(LinuxKey.up)) == "\u{1b}[A" && text(ConsoleBytes.key(LinuxKey.up, applicationCursor: true)) == "\u{1b}OA", "up")
        check(text(ConsoleBytes.key(LinuxKey.left, M(ctrl: true))) == "\u{1b}[1;5D", "Ctrl+Left")
        check(text(ConsoleBytes.key(LinuxKey.function(1))) == "\u{1b}OP" && text(ConsoleBytes.key(LinuxKey.function(5))) == "\u{1b}[15~", "F1, F5")
        check(text(ConsoleBytes.key(LinuxKey.function(10))) == "\u{1b}[21~" && text(ConsoleBytes.key(LinuxKey.function(12))) == "\u{1b}[24~", "F10, F12")
        check(text(ConsoleBytes.key(LinuxKey.delete)) == "\u{1b}[3~" && text(ConsoleBytes.key(LinuxKey.pageDown)) == "\u{1b}[6~", "Del, PgDn")
        check(text(ConsoleBytes.key(LinuxKey.home)) == "\u{1b}[H" && text(ConsoleBytes.key(LinuxKey.insert)) == "\u{1b}[2~", "Home, Ins")
        check(ConsoleBytes.key(LinuxKey.superKey).isEmpty, "Super has no byte")
        check(ConsoleBytes.typed(UInt8(ascii: "c"), M(ctrl: true)) == [3] && ConsoleBytes.typed(UInt8(ascii: "D"), M(ctrl: true)) == [4], "Ctrl+C, Ctrl+D")
        check(ConsoleBytes.typed(UInt8(ascii: "b"), M(alt: true)) == [27, 98], "Alt+B")
        check(M([29: .once, 56: .locked]) == M(ctrl: true, alt: true), "from the latch")

        if failures > 0 { print("test_key_model: \(failures) failed"); exit(1) }
        print("test_key_model: ok")
    }
}
