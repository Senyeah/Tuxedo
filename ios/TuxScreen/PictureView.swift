// SPDX-License-Identifier: GPL-2.0-or-later
import SwiftUI
import UIKit

/// The picture, its finger touches, the pointer position for the fallback, and the key presses for no GCKeyboard.
struct PictureRepresentable: UIViewRepresentable {
    let model: ScreenModel
    // Values, not only the model: SwiftUI skips the update when no stored value changed.
    var videoSize: CGSize
    var phoneState: LinkState
    var showsDisconnect: Bool

    func makeUIView(context: Context) -> PictureUIView {
        PictureUIView(model: model)
    }

    func updateUIView(_ view: PictureUIView, context: Context) {
        view.videoSize = videoSize
        view.refreshCursor()
        view.checkHitTest(why: "phone state \(phoneState), disconnect shown \(showsDisconnect)")
    }

    static func dismantleUIView(_ view: PictureUIView, coordinator: ()) { view.surface.cancelAll() }
}

final class PictureUIView: UIView {
    let surface: TouchSurface
    private let model: ScreenModel
    private let hover = UIHoverGestureRecognizer()
    private let drag = UIPanGestureRecognizer()

    private var lastFrame: CGRect?
    private var lastPicture: CGRect?
    private var lastHitKey = ""

    var videoSize = CGSize.zero {
        didSet {
            if oldValue != videoSize {
                ScreenLog.log("view", "video size \(oldValue.width)x\(oldValue.height) -> \(videoSize.width)x\(videoSize.height)")
                setNeedsLayout()
            }
        }
    }

    @MainActor
    init(model: ScreenModel) {
        self.model = model
        surface = TouchSurface(sink: LinkTouchSink { [weak model] in model?.send($0) })
        super.init(frame: .zero)
        backgroundColor = .black
        layer.addSublayer(model.video.layer)
        layer.addSublayer(model.cursor.layer)
        addSubview(surface)
        surface.onReveal = { [weak model] in model?.revealDisconnect() }
        surface.onTrace = { [weak model] t in MainActor.assumeIsolated { model?.touchTrace(t) } }
        surface.onCancelled = { [weak model] p, size in MainActor.assumeIsolated { model?.touchCancelled(at: p, in: size) } }
        addInteraction(UIPointerInteraction(delegate: self)) // the guest draws its own pointer
        // The pointer recognizers see the pointer only. They never hold back or cancel a finger.
        let pointerOnly = [NSNumber(value: UITouch.TouchType.indirectPointer.rawValue)]
        for g in [hover, drag] as [UIGestureRecognizer] {
            g.allowedTouchTypes = pointerOnly
            g.cancelsTouchesInView = false
            g.delaysTouchesBegan = false
            g.delaysTouchesEnded = false
            g.addTarget(self, action: #selector(pointer(_:)))
            addGestureRecognizer(g)
        }
    }

    required init?(coder: NSCoder) { fatalError("made in code") }

    override var canBecomeFirstResponder: Bool { true }

    override func layoutSubviews() {
        super.layoutSubviews()
        CATransaction.begin()
        CATransaction.setDisableActions(true)
        model.video.layer.frame = pictureArea
        CATransaction.commit()
        surface.frame = bounds
        surface.picture = videoRect
        refreshCursor()
        if lastFrame != surface.frame || lastPicture != surface.picture {
            lastFrame = surface.frame
            lastPicture = surface.picture
            ScreenLog.log("view", "layout surface=\(ScreenModel.text(surface.frame)) picture=\(ScreenModel.text(surface.picture)) video=\(videoSize.width)x\(videoSize.height) window=\(window != nil)")
            checkHitTest(why: "layout")
        }
    }

    /// The cursor layer follows the picture, and shows only while the picture runs.
    func refreshCursor() {
        let active = model.screen == .picture && model.phoneState == .running && videoSize.width > 0
        model.cursor.setPicture(active: active, scanout: videoSize, picture: videoRect, screenScale: window?.screen.scale ?? traitCollection.displayScale)
    }

    /// Logs which view wins a hit test at the centre of the picture. It must be the touch surface. Logged when the answer changes.
    func checkHitTest(why: String) {
        guard window != nil, bounds.width > 0, bounds.height > 0 else { return }
        // After the hierarchy has settled: SwiftUI adds its overlays in the same pass.
        DispatchQueue.main.async { [weak self] in
            guard let self, let window = self.window else { return }
            let centre = self.convert(CGPoint(x: self.bounds.midX, y: self.bounds.midY), to: window)
            let hit = window.hitTest(centre, with: nil)
            let name = hit.map { String(describing: type(of: $0)) } ?? "nil"
            let ok = hit === self.surface
            let key = "\(name) \(ok)"
            guard key != self.lastHitKey else { return }
            self.lastHitKey = key
            ScreenLog.log("view", "hitTest at centre \(ScreenModel.text(centre)) (\(why)): winner=\(name) isTouchSurface=\(ok)\(ok ? "" : " <-- something covers the touch surface")")
        }
    }

    /// The view minus the margin (see PictureInset). The guest was asked for exactly this size.
    private var pictureArea: CGRect { PictureInset.area(in: bounds.size, inset: model.edgeInset) }

    /// The picture inside the view, as the layer's aspect fit draws it.
    var videoRect: CGRect { TouchMapping.pictureRect(guest: videoSize, in: pictureArea) }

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

extension PictureUIView: UIPointerInteractionDelegate {
    func pointerInteraction(_ interaction: UIPointerInteraction, styleFor region: UIPointerRegion) -> UIPointerStyle? { .hidden() }
}
