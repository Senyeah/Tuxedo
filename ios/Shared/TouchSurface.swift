// SPDX-License-Identifier: GPL-2.0-or-later
import UIKit

/// Fingers on the picture as touch contacts (LINUX-PLAN-12): each finger is a contact, at its place in the picture.
/// Only fingers count: a real trackpad or mouse goes elsewhere, unless `pointerClick` takes a click as a contact.
/// Four fingers call `onReveal` on a tap.
final class TouchSurface: UIView, UIPointerInteractionDelegate {
    private static let tapTime: TimeInterval = 0.6
    private static let tapTravel: CGFloat = 24

    var picture: CGRect = .zero
    var sink: TouchSink
    /// A quick tap with four fingers. Nothing of it went to the sink.
    var onReveal: (() -> Void)?
    /// Set: two fingers move the app's view and not the guest; the points the two moved.
    var onPan: ((CGSize) -> Void)?
    /// Every contact that goes down, for the owner's log.
    var onContactDown: ((_ slot: Int, _ x: Int, _ y: Int) -> Void)?
    /// All fingers are up.
    var onAllLifted: (() -> Void)?
    /// What happened to each contact that went down, for the owner's log. Nil: no cost.
    var onTrace: ((Trace) -> Void)?
    /// The system pointer is hidden over the surface. The guest draws its own.
    var hidesPointer = true
    /// The system took a finger away: its point, and the surface size.
    var onCancelled: ((_ point: CGPoint, _ size: CGSize) -> Void)?
    /// Set: a pointer's click can be a contact (PointerClick). Nil: no pointer touch is sent.
    var pointerClick: ((_ secondary: Bool, _ at: CGPoint) -> PointerClick.Verdict)?

    enum Trace {
        /// The contact went to the sink as slot, at x and y of the picture.
        case sent(raw: CGPoint, picture: CGRect, slot: Int, x: Int, y: Int)
        /// The contact reached the surface and was not sent. `raw` is nil when no finger is among the touches.
        case notSent(reason: String, raw: CGPoint?, picture: CGRect)
    }

    private var slots = TouchSlots<ObjectIdentifier>()
    private var down = Set<ObjectIdentifier>() /* every finger on the view, sent or not */
    private var pointers = Set<ObjectIdentifier>() /* pointer clicks that count as fingers */
    private var revealing = false /* four fingers: nothing goes to the guest until all lift */
    private var panning = false /* two or three fingers with onPan: nothing goes to the guest until all lift */
    private var started = Date()
    private var travelled: CGFloat = 0

    init(sink: TouchSink) {
        self.sink = sink
        super.init(frame: .zero)
        isMultipleTouchEnabled = true
        backgroundColor = .clear
        addInteraction(UIPointerInteraction(delegate: self))
    }

    required init?(coder: NSCoder) { fatalError("made in code") }

    func pointerInteraction(_ interaction: UIPointerInteraction, styleFor region: UIPointerRegion) -> UIPointerStyle? { hidesPointer ? .hidden() : nil }

    /// UIKit does not always end a view's touches when it leaves the window.
    override func didMoveToWindow() {
        super.didMoveToWindow()
        guard window == nil else { return }
        cancelAll()
        down.removeAll()
        pointers.removeAll()
        revealing = false
        panning = false
    }

    func cancelAll() {
        guard !slots.isEmpty else { return }
        _ = slots.releaseAll()
        sink.touchCancel()
    }

    /// A mouse device took the pointer over: its click goes on as the mouse's button.
    func cancelPointers() {
        guard !pointers.isEmpty else { return }
        down.subtract(pointers)
        pointers.removeAll()
        cancelAll()
    }

    private func fingers(_ touches: Set<UITouch>) -> [UITouch] {
        touches.filter { $0.type != .indirectPointer || pointers.contains(ObjectIdentifier($0)) }
    }

    private func send(_ slot: Int, _ phase: Int, _ t: UITouch) {
        let g = TouchMapping.position(t.preciseLocation(in: self), in: picture)
        sink.touch(slot: slot, phase: phase, x: g.x, y: g.y)
        if phase == 0 {
            onContactDown?(slot, g.x, g.y)
            onTrace?(.sent(raw: t.preciseLocation(in: self), picture: picture, slot: slot, x: g.x, y: g.y))
        }
    }

    override func touchesBegan(_ touches: Set<UITouch>, with event: UIEvent?) {
        var refused = "indirect pointer"
        for t in touches where t.type == .indirectPointer {
            switch pointerClick?(event?.buttonMask.contains(.secondary) ?? false, t.location(in: self)) {
            case .contact?: pointers.insert(ObjectIdentifier(t))
            case .notSent(let why)?: refused = why
            case nil: break
            }
        }
        let new = fingers(touches)
        guard !new.isEmpty else {
            onTrace?(.notSent(reason: refused, raw: touches.first.map { $0.location(in: self) }, picture: picture))
            return
        }
        if down.isEmpty {
            started = Date()
            travelled = 0
        }
        down.formUnion(new.map(ObjectIdentifier.init))
        if down.count >= 4 && !revealing {
            revealing = true
            cancelAll()
        }
        guard !revealing else {
            for t in new { onTrace?(.notSent(reason: "four-finger reveal", raw: t.preciseLocation(in: self), picture: picture)) }
            return
        }
        if onPan != nil && down.count >= 2 && !panning {
            panning = true
            cancelAll() // the first finger of the two was a contact
        }
        guard !panning else { return }
        var sent = false
        for t in new {
            /* A touch on the border stays the app's. */
            let raw = t.preciseLocation(in: self)
            guard TouchMapping.startsInside(raw, picture) else {
                onTrace?(.notSent(reason: "outside the picture", raw: raw, picture: picture))
                continue
            }
            guard let slot = slots.take(ObjectIdentifier(t)) else {
                onTrace?(.notSent(reason: "no free slot", raw: raw, picture: picture))
                continue
            }
            send(slot, 0, t)
            sent = true
        }
        if sent { sink.touchFrame() }
    }

    override func touchesMoved(_ touches: Set<UITouch>, with event: UIEvent?) {
        var moved = false
        var pan = CGSize.zero
        for t in fingers(touches) {
            let now = t.location(in: self), before = t.previousLocation(in: self)
            travelled += abs(now.x - before.x) + abs(now.y - before.y)
            pan.width += now.x - before.x
            pan.height += now.y - before.y
            guard let slot = slots.slot(ObjectIdentifier(t)) else { continue }
            send(slot, 1, t)
            moved = true
        }
        /* One frame per event: fingers move together. */
        if moved { sink.touchFrame() }
        if panning && down.count >= 2 && down.count < 4 {
            onPan?(CGSize(width: pan.width / CGFloat(down.count), height: pan.height / CGFloat(down.count)))
        }
    }

    /* Linux has no cancel for one contact: a cancelled touch lifts. */
    override func touchesEnded(_ touches: Set<UITouch>, with event: UIEvent?) { lift(touches) }
    override func touchesCancelled(_ touches: Set<UITouch>, with event: UIEvent?) {
        for t in fingers(touches) { onCancelled?(t.location(in: self), bounds.size) }
        lift(touches)
    }

    private func lift(_ touches: Set<UITouch>) {
        var lifted = false
        for t in fingers(touches) {
            let id = ObjectIdentifier(t)
            down.remove(id)
            pointers.remove(id)
            guard let slot = slots.release(id) else { continue }
            sink.touch(slot: slot, phase: 2, x: 0, y: 0)
            lifted = true
        }
        if lifted { sink.touchFrame() }
        guard down.isEmpty else { return }
        panning = false
        if revealing {
            revealing = false
            if Date().timeIntervalSince(started) < Self.tapTime, travelled < Self.tapTravel { onReveal?() }
        }
        onAllLifted?()
    }
}
