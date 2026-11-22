// SPDX-License-Identifier: GPL-2.0-or-later
import SwiftUI
import UIKit

/// The iPad's screen while the picture is on a display: a dark surface that works as a trackpad.
struct TrackpadRepresentable: UIViewRepresentable {
    let model: ScreenModel
    // Values, not only the model: SwiftUI skips the update when no stored value changed.
    var settingsOpen: Bool
    var sendsMouse: Bool
    var keyboardOpen: Bool

    func makeUIView(context: Context) -> TrackpadUIView { TrackpadUIView(model: model) }

    func updateUIView(_ view: TrackpadUIView, context: Context) {
        view.sendsMouse = sendsMouse
        view.settingsOpen = settingsOpen
        view.keyboardOpen = keyboardOpen
    }

    static func dismantleUIView(_ view: TrackpadUIView, coordinator: ()) { view.cancelFingers() }
}

final class TrackpadUIView: InputHostView, UIPointerInteractionDelegate {
    /// The page colour of Theme.swift, always dark: it is a screen to look away from.
    static let ground = UIColor(red: 11 / 255, green: 12 / 255, blue: 16 / 255, alpha: 1)

    private var gesture = TrackpadGesture()
    private var ids: [ObjectIdentifier: Int] = [:]
    private var nextID = 1
    private var timer: Timer?
    private var pointerInteraction: UIPointerInteraction!
    /// Sees the wheel and trackpad scrolls as iPadOS turns them, to learn its direction. It takes no finger.
    private let scrollPan = UIPanGestureRecognizer()

    var sendsMouse = true {
        didSet { if oldValue != sendsMouse { pointerInteraction.invalidate() } }
    }

    /// The panel is open: nothing goes to the guest, and a held button is let go.
    var settingsOpen = false {
        didSet { if settingsOpen, !oldValue { cancelFingers() } }
    }

    @MainActor
    override init(model: ScreenModel) {
        super.init(model: model)
        backgroundColor = Self.ground
        isMultipleTouchEnabled = true
        isAccessibilityElement = false
        pointerInteraction = UIPointerInteraction(delegate: self)
        addInteraction(pointerInteraction)
        scrollPan.allowedScrollTypesMask = .all
        scrollPan.allowedTouchTypes = []
        scrollPan.cancelsTouchesInView = false
        scrollPan.addTarget(self, action: #selector(scrolled(_:)))
        addGestureRecognizer(scrollPan)
    }

    required init?(coder: NSCoder) { fatalError("made in code") }

    func pointerInteraction(_ interaction: UIPointerInteraction, styleFor region: UIPointerRegion) -> UIPointerStyle? { sendsMouse ? .hidden() : nil }

    @MainActor @objc private func scrolled(_ g: UIPanGestureRecognizer) {
        guard g.state == .began || g.state == .changed else { return }
        let t = g.translation(in: self)
        g.setTranslation(.zero, in: self)
        model.scrollPan(deltaY: Double(t.y))
    }

    // MARK: fingers

    private func fingers(_ touches: Set<UITouch>) -> [UITouch] { touches.filter { $0.type != .indirectPointer } }

    @MainActor
    override func touchesBegan(_ touches: Set<UITouch>, with event: UIEvent?) {
        guard !settingsOpen else { return }
        let new = fingers(touches)
        if ids.isEmpty, !new.isEmpty { configure() }
        for t in new {
            let id = nextID
            nextID += 1
            ids[ObjectIdentifier(t)] = id
            run(gesture.down(id, at: t.location(in: self), now: t.timestamp))
        }
        arm()
    }

    @MainActor
    override func touchesMoved(_ touches: Set<UITouch>, with event: UIEvent?) {
        guard !settingsOpen else { return }
        var samples: [(id: Int, at: CGPoint)] = []
        var now: TimeInterval = 0
        for t in fingers(touches) {
            guard let id = ids[ObjectIdentifier(t)] else { continue }
            samples.append((id, t.location(in: self)))
            now = max(now, t.timestamp)
        }
        guard !samples.isEmpty else { return }
        run(gesture.moved(samples, now: now))
    }

    @MainActor
    override func touchesEnded(_ touches: Set<UITouch>, with event: UIEvent?) { lift(touches, cancelled: false) }

    @MainActor
    override func touchesCancelled(_ touches: Set<UITouch>, with event: UIEvent?) { lift(touches, cancelled: true) }

    @MainActor
    private func lift(_ touches: Set<UITouch>, cancelled: Bool) {
        for t in fingers(touches) {
            guard let id = ids.removeValue(forKey: ObjectIdentifier(t)) else { continue }
            run(gesture.up(id, now: t.timestamp, cancelled: cancelled))
        }
        arm()
    }

    /// Lets go of every finger and button, for the panel, the end of the mode and the end of the view.
    @MainActor
    func cancelFingers() {
        ids.removeAll()
        run(gesture.cancelAll())
        model.input.releasePad()
        arm()
    }

    override func didMoveToWindow() {
        super.didMoveToWindow()
        if window == nil { timer?.invalidate(); timer = nil }
    }

    /// The owner's settings, read at the start of each gesture.
    @MainActor
    private func configure() {
        let c = model.inputConfig()
        gesture.config = TrackpadGesture.Config(speed: c.pointerSpeed, natural: c.reverseScroll, sizeFactor: TrackpadGesture.sizeFactor(guest: model.videoSize))
    }

    @MainActor
    private func run(_ actions: [TrackpadGesture.Action]) {
        for a in actions { model.trackpad(a) }
    }

    /// The hold timer, for a finger that stays put.
    @MainActor
    private func arm() {
        timer?.invalidate()
        timer = nil
        guard let at = gesture.nextWake else { return }
        let wait = max(at - ProcessInfo.processInfo.systemUptime, 0)
        let t = Timer(timeInterval: wait, repeats: false) { [weak self] _ in
            MainActor.assumeIsolated {
                guard let self else { return }
                self.run(self.gesture.tick(now: ProcessInfo.processInfo.systemUptime))
                self.arm()
            }
        }
        RunLoop.main.add(t, forMode: .common)
        timer = t
    }
}
