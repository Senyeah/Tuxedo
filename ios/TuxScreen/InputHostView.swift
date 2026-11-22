// SPDX-License-Identifier: GPL-2.0-or-later
import UIKit

/// The view under the iPad's keyboard: the system keyboard's text and the keys of a keyboard that GameController does not see.
/// The picture view and the trackpad view are both one, so the keyboard works on either.
class InputHostView: UIView {
    let model: ScreenModel
    private let typer = KeyTypeView()
    private var ignoringHide = 0
    private var hideObserver: NSObjectProtocol?

    var keyboardOpen = false {
        didSet {
            guard oldValue != keyboardOpen else { return }
            if keyboardOpen {
                typer.becomeFirstResponder()
            } else if typer.isFirstResponder {
                ignoringHide += 1
                typer.resignFirstResponder()
                becomeFirstResponder()
                DispatchQueue.main.asyncAfter(deadline: .now() + 0.5) { [weak self] in self?.ignoringHide -= 1 }
            }
        }
    }

    @MainActor
    init(model: ScreenModel) {
        self.model = model
        super.init(frame: .zero)
        typer.onText = { [weak model] t in MainActor.assumeIsolated { model?.typeText(t) } }
        typer.onDelete = { [weak model] in MainActor.assumeIsolated { model?.typeBackspace() } }
        addSubview(typer)
    }

    required init?(coder: NSCoder) { fatalError("made in code") }

    override var canBecomeFirstResponder: Bool { true }

    @MainActor
    override func didMoveToWindow() {
        super.didMoveToWindow()
        if let window {
            model.use(scene: window.windowScene)
            becomeFirstResponder()
            if hideObserver == nil {
                hideObserver = NotificationCenter.default.addObserver(forName: UIResponder.keyboardWillHideNotification, object: nil, queue: .main) { [weak self] _ in
                    MainActor.assumeIsolated {
                        guard let self, self.ignoringHide == 0, self.keyboardOpen else { return }
                        self.model.keyboardHidBySystem()
                    }
                }
            }
        } else {
            resignFirstResponder()
            if let hideObserver { NotificationCenter.default.removeObserver(hideObserver) }
            hideObserver = nil
        }
    }

    // MARK: keys when no GCKeyboard is present

    @MainActor
    override func pressesBegan(_ presses: Set<UIPress>, with event: UIPressesEvent?) {
        var rest = Set<UIPress>()
        for p in sorted(presses, down: true) {
            guard let usage = p.key?.keyCode.rawValue else { rest.insert(p); continue }
            model.input.press(usage: Int(usage), down: true)
        }
        if !rest.isEmpty { super.pressesBegan(rest, with: event) }
    }

    @MainActor
    override func pressesEnded(_ presses: Set<UIPress>, with event: UIPressesEvent?) {
        release(presses, event)
    }

    @MainActor
    override func pressesCancelled(_ presses: Set<UIPress>, with event: UIPressesEvent?) {
        release(presses, event)
    }

    @MainActor
    private func release(_ presses: Set<UIPress>, _ event: UIPressesEvent?) {
        var rest = Set<UIPress>()
        for p in sorted(presses, down: false) {
            guard let usage = p.key?.keyCode.rawValue else { rest.insert(p); continue }
            model.input.press(usage: Int(usage), down: false)
        }
        if !rest.isEmpty { super.pressesEnded(rest, with: event) }
    }

    /// A chord can come in one unordered set: modifiers go down first and up last.
    private func sorted(_ presses: Set<UIPress>, down: Bool) -> [UIPress] {
        presses.sorted { a, b in
            let x = a.key?.keyCode.rawValue ?? 0, y = b.key?.keyCode.rawValue ?? 0
            let ax = (0xE0...0xE7).contains(x), bx = (0xE0...0xE7).contains(y)
            if ax != bx { return down ? ax : !ax }
            return x < y
        }
    }
}
