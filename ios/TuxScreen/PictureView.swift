// SPDX-License-Identifier: GPL-2.0-or-later
import SwiftUI
import UIKit

/// The picture, its finger touches, the pointer position for the fallback, and the key presses for no GCKeyboard.
struct PictureRepresentable: UIViewRepresentable {
    let model: ScreenModel
    // Values, not only the model: SwiftUI skips the update when no stored value changed.
    var videoSize: CGSize
    var phoneState: LinkState
    var controlsVisible: Bool
    var settingsOpen: Bool
    var sendsMouse: Bool
    var keyboardOpen: Bool

    func makeUIView(context: Context) -> PictureUIView {
        PictureUIView(model: model)
    }

    func updateUIView(_ view: PictureUIView, context: Context) {
        view.videoSize = videoSize
        view.sendsMouse = sendsMouse
        view.settingsOpen = settingsOpen
        view.keyboardOpen = keyboardOpen
        view.refreshCursor()
        view.checkHitTest(why: "phone state \(phoneState), cog shown \(controlsVisible), settings open \(settingsOpen)")
    }

    static func dismantleUIView(_ view: PictureUIView, coordinator: ()) { view.surface.cancelAll() }
}

final class PictureUIView: InputHostView {
    let surface: TouchSurface
    private let hover = UIHoverGestureRecognizer()
    private let drag = UIPanGestureRecognizer()
    /// Sees the wheel and trackpad scrolls as iPadOS turns them, to learn its direction. It takes no finger.
    private let scrollPan = UIPanGestureRecognizer()
    private var pointerInteraction: UIPointerInteraction!
    private var changes: NSObjectProtocol?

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

    var sendsMouse = true {
        didSet {
            guard oldValue != sendsMouse else { return }
            surface.hidesPointer = sendsMouse
            pointerInteraction.invalidate()
        }
    }

    /// The panel is open: a finger still down is lifted in the guest.
    var settingsOpen = false {
        didSet { if settingsOpen, !oldValue { surface.cancelAll() } }
    }

    @MainActor
    override init(model: ScreenModel) {
        surface = TouchSurface(sink: LinkTouchSink { [weak model] in model?.send($0) })
        super.init(model: model)
        backgroundColor = .black
        claimPicture()
        changes = NotificationCenter.default.addObserver(forName: .tuxScreenChanged, object: nil, queue: .main) { [weak self] _ in
            MainActor.assumeIsolated { self?.claimPicture() }
        }
        addSubview(surface)
        surface.onReveal = { [weak model] in model?.toggleControls() }
        surface.onContactDown = { [weak model] _, _, _ in MainActor.assumeIsolated { model?.contactDown = true } }
        surface.onAllLifted = { [weak model] in MainActor.assumeIsolated { model?.contactDown = false } }
        surface.onTrace = { [weak model] t in MainActor.assumeIsolated { model?.touchTrace(t) } }
        surface.onCancelled = { [weak model] p, size in MainActor.assumeIsolated { model?.touchCancelled(at: p, in: size) } }
        pointerInteraction = UIPointerInteraction(delegate: self)
        addInteraction(pointerInteraction) // the guest draws its own pointer, unless the mouse is not sent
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
        scrollPan.allowedScrollTypesMask = .all
        scrollPan.allowedTouchTypes = []
        scrollPan.cancelsTouchesInView = false
        scrollPan.delaysTouchesBegan = false
        scrollPan.delaysTouchesEnded = false
        scrollPan.addTarget(self, action: #selector(scrolled(_:)))
        addGestureRecognizer(scrollPan)
    }

    required init?(coder: NSCoder) { fatalError("made in code") }

    deinit { if let changes { NotificationCenter.default.removeObserver(changes) } }

    /// The picture is on this screen only while the target is the iPad's own.
    @MainActor private func claimPicture() {
        guard model.target == .padScreen else { return }
        model.attachPicture(to: self, name: "iPad screen")
        setNeedsLayout()
    }

    override func layoutSubviews() {
        super.layoutSubviews()
        if model.video.layer.superlayer === layer {
            CATransaction.begin()
            CATransaction.setDisableActions(true)
            model.video.layer.frame = pictureArea
            CATransaction.commit()
        }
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
        guard model.video.layer.superlayer === layer else { return }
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

    /// A scroll step as iPadOS delivers it: the system's direction is in it. The model compares it with the raw wheel.
    @MainActor @objc private func scrolled(_ g: UIPanGestureRecognizer) {
        guard g.state == .began || g.state == .changed else { return }
        let t = g.translation(in: self)
        g.setTranslation(.zero, in: self)
        model.scrollPan(deltaY: Double(t.y))
    }

    @MainActor @objc private func pointer(_ g: UIGestureRecognizer) {
        guard g.state == .began || g.state == .changed else { return }
        let p = TouchMapping.position(g.location(in: self), in: videoRect)
        model.input.pointerMoved(x: p.x, y: p.y)
    }
}

extension PictureUIView: UIPointerInteractionDelegate {
    func pointerInteraction(_ interaction: UIPointerInteraction, styleFor region: UIPointerRegion) -> UIPointerStyle? { sendsMouse ? .hidden() : nil }
}

/// The view that asks for the system keyboard. Its text goes to the guest as key presses (ScreenModel.typeText).
/// Hardware keys pass up to the picture view, which sends them.
final class KeyTypeView: UIView, UIKeyInput {
    var onText: ((String) -> Void)?
    var onDelete: (() -> Void)?

    // A terminal-like keyboard: nothing corrects, capitalises or replaces what is typed.
    var autocorrectionType = UITextAutocorrectionType.no
    var autocapitalizationType = UITextAutocapitalizationType.none
    var spellCheckingType = UITextSpellCheckingType.no
    var smartQuotesType = UITextSmartQuotesType.no
    var smartDashesType = UITextSmartDashesType.no
    var smartInsertDeleteType = UITextSmartInsertDeleteType.no
    var keyboardType = UIKeyboardType.asciiCapable

    override init(frame: CGRect) {
        super.init(frame: frame)
        inputAssistantItem.leadingBarButtonGroups = []
        inputAssistantItem.trailingBarButtonGroups = []
        isAccessibilityElement = false
    }

    required init?(coder: NSCoder) { fatalError("made in code") }

    override var canBecomeFirstResponder: Bool { true }
    var hasText: Bool { true } // the delete key works at all times

    func insertText(_ text: String) { onText?(text) }
    func deleteBackward() { onDelete?() }
}
