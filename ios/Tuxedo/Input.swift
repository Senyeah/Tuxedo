// SPDX-License-Identifier: GPL-2.0-or-later
import SwiftUI
import UIKit

/// Types into the guest. Two invisible views take turns holding the keyboard: one that asks for the
/// on-screen keyboard, with the key row above it, and one that doesn't, so that a
/// hardware keyboard works whether or not that is open.
struct KeyboardCatcher: UIViewRepresentable {
    @Binding var active: Bool
    /// The console view holds the keyboard instead.
    var suspended = false

    func makeUIView(context: Context) -> Holder { Holder() }

    func updateUIView(_ view: Holder, context: Context) {
        view.typer.onHide = { active = false }
        if !active || suspended, view.typer.keys.state.page { view.typer.keys.state.page = false }
        view.typing = active
        view.suspended = suspended
        DispatchQueue.main.async { view.takeKeyboard() }
    }

    final class Holder: UIView {
        let listener = KeyListener()
        let typer = CatcherView()
        var typing = false
        var suspended = false
        private var hiding: NSObjectProtocol?
        private var released: NSObjectProtocol?

        override init(frame: CGRect) {
            super.init(frame: frame)
            addSubview(listener)
            addSubview(typer)
            hiding = NotificationCenter.default.addObserver(forName: UIResponder.keyboardWillHideNotification,
                                                            object: nil, queue: .main) { [weak self] _ in
                self?.keyboardHid()
            }
            released = NotificationCenter.default.addObserver(forName: .consoleReleasedKeys, object: nil, queue: .main) { [weak self] _ in
                DispatchQueue.main.async { self?.takeKeyboard() }
            }
        }

        required init?(coder: NSCoder) { fatalError("made in code") }

        deinit {
            if let hiding { NotificationCenter.default.removeObserver(hiding) }
            if let released { NotificationCenter.default.removeObserver(released) }
        }

        /// iPadOS's own hide-keyboard key closes the keyboard without asking the app, which then went on
        /// keeping the guest small, with room for a keyboard that was gone. Stop typing as the row's button does.
        /// A sheet taking the keyboard isn't that: it is handed back when the sheet closes.
        private func keyboardHid() {
            guard typing, let window, window.rootViewController?.presentedViewController == nil else { return }
            typer.onHide()
        }

        override func didMoveToWindow() {
            super.didMoveToWindow()
            takeKeyboard()
        }

        /// Called often, which also takes the keyboard back after a sheet has had it.
        func takeKeyboard() {
            guard let window, window.rootViewController?.presentedViewController == nil else { return }
            if suspended {
                if typer.isFirstResponder { typer.resignFirstResponder() }
                if listener.isFirstResponder { listener.resignFirstResponder() }
                return
            }
            let holder: UIView = typing ? typer : listener
            if !holder.isFirstResponder { holder.becomeFirstResponder() }
        }
    }

    /// Whichever view holds the keyboard hears a hardware keyboard's keys here.
    class KeyListener: UIView {
        override var canBecomeFirstResponder: Bool { true }
        /// Fingers belong to the session (they drive the guest's trackpad), not to iPadOS's undo/copy/paste bar.
        override var editingInteractionConfiguration: UIEditingInteractionConfiguration { .none }

        override func pressesBegan(_ presses: Set<UIPress>, with event: UIPressesEvent?) {
            let rest = HardwareKeys.send(presses, down: true)
            if !rest.isEmpty { super.pressesBegan(rest, with: event) }
        }

        override func pressesEnded(_ presses: Set<UIPress>, with event: UIPressesEvent?) {
            let rest = HardwareKeys.send(presses, down: false)
            if !rest.isEmpty { super.pressesEnded(rest, with: event) }
        }

        override func pressesCancelled(_ presses: Set<UIPress>, with event: UIPressesEvent?) {
            let rest = HardwareKeys.send(presses, down: false)
            if !rest.isEmpty { super.pressesCancelled(rest, with: event) }
        }
    }

    final class CatcherView: KeyListener, UIKeyInput {
        var onHide: () -> Void = {}
        private let machine = MachineKeys()
        private(set) lazy var keys: KeyboardParts = {
            let parts = KeyboardParts(sink: machine) { [weak self] in self?.reloadInputViews() }
            parts.hide = { [weak self] in self?.onHide() }
            return parts
        }()

        override var inputAccessoryView: UIView? { keys.row }
        override var inputView: UIView? { keys.state.page ? keys.page : nil }
        var hasText: Bool { true }
        var autocorrectionType: UITextAutocorrectionType = .no
        var autocapitalizationType: UITextAutocapitalizationType = .none
        var spellCheckingType: UITextSpellCheckingType = .no
        var smartQuotesType: UITextSmartQuotesType = .no
        var smartDashesType: UITextSmartDashesType = .no

        func insertText(_ text: String) {
            guard !HardwareKeys.keyJustPressed else { return }
            for c in text { Keys.type(c) }
            StickyKeys.shared.used()
        }

        func deleteBackward() {
            guard !HardwareKeys.keyJustPressed else { return }
            Keys.press(Keys.backspace)
            StickyKeys.shared.used()
        }
    }
}

/// Linux input key codes, which the guest's keyboard device takes.
enum Keys {
    static let backspace: UInt16 = 14
    static let shift: UInt16 = 42
    static let escape: UInt16 = 1
    static let tab: UInt16 = 15
    static let control: UInt16 = 29
    static let option: UInt16 = 56
    static let command: UInt16 = 125
    static let up: UInt16 = 103
    static let left: UInt16 = 105
    static let right: UInt16 = 106
    static let down: UInt16 = 108
    private static let letters: [Character: UInt16] = [
        "q": 16, "w": 17, "e": 18, "r": 19, "t": 20, "y": 21, "u": 22, "i": 23, "o": 24, "p": 25,
        "a": 30, "s": 31, "d": 32, "f": 33, "g": 34, "h": 35, "j": 36, "k": 37, "l": 38,
        "z": 44, "x": 45, "c": 46, "v": 47, "b": 48, "n": 49, "m": 50,
    ]
    private static let plain: [Character: UInt16] = [
        "1": 2, "2": 3, "3": 4, "4": 5, "5": 6, "6": 7, "7": 8, "8": 9, "9": 10, "0": 11,
        "-": 12, "=": 13, "\t": 15, "[": 26, "]": 27, "\n": 28, ";": 39, "'": 40, "`": 41, "\\": 43,
        ",": 51, ".": 52, "/": 53, " ": 57,
    ]
    private static let shifted: [Character: UInt16] = [
        "!": 2, "@": 3, "#": 4, "$": 5, "%": 6, "^": 7, "&": 8, "*": 9, "(": 10, ")": 11,
        "_": 12, "+": 13, "{": 26, "}": 27, ":": 39, "\"": 40, "~": 41, "|": 43,
        "<": 51, ">": 52, "?": 53,
    ]

    static func press(_ code: UInt16, shifted: Bool = false) {
        if shifted { tux_vm_key(shift, 1) }
        tux_vm_key(code, 1)
        tux_vm_key(code, 0)
        if shifted { tux_vm_key(shift, 0) }
    }

    /// A letter (or space) with a modifier held.
    static func chord(_ modifier: UInt16, _ c: Character) {
        tux_vm_key(modifier, 1)
        type(c)
        tux_vm_key(modifier, 0)
    }

    /// One character at a time, for what the guest has to keep up with.
    @MainActor static func typeSlowly(_ text: String) async {
        for c in text {
            type(c)
            try? await Task.sleep(nanoseconds: 25_000_000)
        }
    }

    static func type(_ c: Character) {
        if let code = letters[c] { press(code) }
        else if let lower = c.lowercased().first, let code = letters[lower] { press(code, shifted: true) }
        else if let code = plain[c] { press(code) }
        else if let code = shifted[c] { press(code, shifted: true) }
    }
}

/// Ctrl, Alt and Super stay down from a tap until the next key or click, so a shortcut takes one finger.
/// A double tap locks one (ModifierLatch).
final class StickyKeys: ObservableObject {
    static let shared = StickyKeys()
    @Published private(set) var latch = ModifierLatch()
    /// The codes the machine holds: the console's modifiers never reach it.
    private var sent: Set<UInt16> = []

    func tap(_ code: UInt16, console: Bool) {
        switch latch.tap(code, at: ProcessInfo.processInfo.systemUptime) {
        case .press:
            guard !console else { return }
            tux_vm_key(code, 1)
            sent.insert(code)
        case .release: lift([code])
        case .none: break
        }
    }

    /// After one key or click.
    func used() { if latch.held.values.contains(.once) { lift(latch.used()) } }

    func releaseAll() { if !latch.held.isEmpty { lift(latch.releaseAll()) } }

    private func lift(_ codes: [UInt16]) {
        for code in codes where sent.remove(code) != nil { tux_vm_key(code, 0) }
    }
}
