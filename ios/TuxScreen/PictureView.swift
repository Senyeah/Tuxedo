// SPDX-License-Identifier: GPL-2.0-or-later
import SwiftUI
import UIKit

/// The picture, its finger touches, the pointer position for the fallback, and the key presses for no GCKeyboard.
struct PictureRepresentable: UIViewRepresentable {
    let model: ScreenModel

    func makeUIView(context: Context) -> PictureUIView {
        PictureUIView(model: model)
    }

    func updateUIView(_ view: PictureUIView, context: Context) {
        view.videoSize = model.videoSize
    }

    static func dismantleUIView(_ view: PictureUIView, coordinator: ()) { view.surface.cancelAll() }
}

final class PictureUIView: UIView {
    let surface: TouchSurface
    private let model: ScreenModel
    private let hover = UIHoverGestureRecognizer()
    private let drag = UIPanGestureRecognizer()

    var videoSize = CGSize.zero {
        didSet { if oldValue != videoSize { setNeedsLayout() } }
    }

    @MainActor
    init(model: ScreenModel) {
        self.model = model
        surface = TouchSurface(sink: LinkTouchSink { [weak model] in model?.send($0) })
        super.init(frame: .zero)
        backgroundColor = .black
        layer.addSublayer(model.video.layer)
        addSubview(surface)
        surface.onReveal = { [weak model] in model?.revealDisconnect() }
        hover.addTarget(self, action: #selector(pointer(_:)))
        addGestureRecognizer(hover)
        // A button held down moves the pointer as a drag, not as a hover.
        drag.allowedTouchTypes = [NSNumber(value: UITouch.TouchType.indirectPointer.rawValue)]
        drag.cancelsTouchesInView = false
        drag.addTarget(self, action: #selector(pointer(_:)))
        addGestureRecognizer(drag)
    }

    required init?(coder: NSCoder) { fatalError("made in code") }

    override var canBecomeFirstResponder: Bool { true }

    override func layoutSubviews() {
        super.layoutSubviews()
        CATransaction.begin()
        CATransaction.setDisableActions(true)
        model.video.layer.frame = bounds
        CATransaction.commit()
        surface.frame = bounds
        surface.picture = videoRect
    }

    /// The picture inside the view, as the layer's aspect fit draws it.
    var videoRect: CGRect { TouchMapping.pictureRect(guest: videoSize, in: bounds) }

    @MainActor
    override func didMoveToWindow() {
        super.didMoveToWindow()
        if let window {
            model.use(scene: window.windowScene)
            becomeFirstResponder()
        } else {
            resignFirstResponder()
        }
    }

    @MainActor @objc private func pointer(_ g: UIGestureRecognizer) {
        guard g.state == .began || g.state == .changed else { return }
        let p = TouchMapping.position(g.location(in: self), in: videoRect)
        model.input.pointerMoved(x: p.x, y: p.y)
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
