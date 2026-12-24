// SPDX-License-Identifier: GPL-2.0-or-later
import UIKit

/// The Mac's pointer in iPhone Mirroring. Its mouse devices send buttons and no motion, so only UIKit's events have
/// the place: a click, a drag or a scroll puts the guest's pointer there. Mirroring sends no hover, so between them the
/// guest's pointer stays behind the Mac's: its image is off the picture then, and the Mac's is the one pointer.
/// This holds while no mouse device has moved the pointer (PointerOwner).
enum MirroredPointer {
    static let tookOver = Notification.Name("tux.pointer.mouseTookOver")
    /// Hover keeps the guest's pointer at the place, so a button that comes with no place of its own is at the right one,
    /// and the guest's pointer image is the true one.
    private(set) static var placeIsLive = false
    private static var clicksLogged = 0, hoversLogged = 0

    /// UIKit alone has the pointer. The pointer lock would hold it in one place.
    static func owns() -> Bool {
        guard !HardwareMouse.shared.hasPointer else { return false }
        PointerLock.pointerFree = true
        return true
    }

    static func sessionStarted() {
        placeIsLive = false
        clicksLogged = 0
        hoversLogged = 0
    }

    /// dragging: the guest's pointer is under the Mac's for as long as the button is down, so its image can show.
    static func place(_ p: CGPoint, in picture: CGRect, dragging: Bool = false) {
        let g = TouchMapping.position(p, in: picture)
        tux_vm_pointer_to(Int32(g.x), Int32(g.y), placeIsLive || dragging ? 1 : 0)
    }

    static func hovered(_ p: CGPoint, in picture: CGRect) {
        placeIsLive = true
        place(p, in: picture)
        guard hoversLogged < 12 else { return }
        hoversLogged += 1
        TuxLog.log("input", "pointer hover at \(Int(p.x)),\(Int(p.y))")
    }

    static func logClick(_ what: String, at p: CGPoint, secondary: Bool) {
        guard clicksLogged < 40 else { return }
        if clicksLogged == 0 { logScene() }
        clicksLogged += 1
        TuxLog.log("input", "pointer click at \(Int(p.x)),\(Int(p.y)): secondary \(secondary), hover \(placeIsLive ? "live" : "not seen"), lock \(PointerLock.locked ? "on" : "off"): \(what)")
    }

    /// A mouse device moved the pointer for the first time: a click that is down is the mouse's from here.
    static func mouseTookOver() { NotificationCenter.default.post(name: tookOver, object: nil) }

    /// What tells a mirrored session from the phone in the hand, for the owner's log.
    private static func logScene() {
        guard let scene = UIApplication.shared.connectedScenes.compactMap({ $0 as? UIWindowScene }).first else { return }
        let size = scene.windows.first?.bounds.size ?? .zero
        TuxLog.log("input", "pointer scene: orientation \(scene.interfaceOrientation.rawValue), window \(Int(size.width))x\(Int(size.height)), capture \(scene.traitCollection.sceneCaptureState.rawValue)")
    }
}

/// UIKit's pointer events for one surface: hover, a click's touch (from the surface), and a wheel or trackpad scroll.
/// It takes no finger.
final class MirroredPointerInput: NSObject {
    /// The guest picture, in the surface's coordinates. Empty: the pointer has no place on this surface.
    var picture: () -> CGRect = { .zero }
    private let pan = UIPanGestureRecognizer()
    private let hover = UIHoverGestureRecognizer()
    private var units = PointerScroll()
    private var scrollsLogged = 0
    private var observer: NSObjectProtocol?
    private var held: Int? /* the button this surface's click holds */
    private var scrollAt: CGPoint? /* where this scroll put the pointer */

    func attach(to view: UIView) {
        pan.allowedScrollTypesMask = .all
        pan.allowedTouchTypes = []
        pan.cancelsTouchesInView = false
        pan.delaysTouchesBegan = false
        pan.delaysTouchesEnded = false
        pan.addTarget(self, action: #selector(scrolled(_:)))
        view.addGestureRecognizer(pan)
        hover.cancelsTouchesInView = false
        hover.addTarget(self, action: #selector(hovered(_:)))
        view.addGestureRecognizer(hover)
        observer = NotificationCenter.default.addObserver(forName: MirroredPointer.tookOver, object: nil, queue: .main) { [weak self] _ in
            self?.cancel()
        }
    }

    deinit { if let observer { NotificationCenter.default.removeObserver(observer) } }

    /// The click's button lets go: the surface went away, or a mouse device has the pointer now.
    func cancel() {
        guard let b = held else { return }
        held = nil
        PointerButtons.guest.release(b, by: .pointer)
    }

    /// A click's touch. phase 0 down, 1 move, 2 up. A click on the border stays the app's.
    func touch(_ phase: Int, at p: CGPoint, secondary: Bool) {
        let picture = picture()
        switch phase {
        case 0:
            guard held == nil else { return }
            guard MirroredPointer.owns() else { return MirroredPointer.logClick("not sent, a mouse device has the pointer", at: p, secondary: secondary) }
            guard TouchMapping.startsInside(p, picture) else { return MirroredPointer.logClick("not sent, outside the picture", at: p, secondary: secondary) }
            MirroredPointer.logClick("button \(secondary ? 1 : 0)", at: p, secondary: secondary)
            MirroredPointer.place(p, in: picture)
            held = secondary ? 1 : 0
            PointerButtons.guest.press(secondary ? 1 : 0, by: .pointer)
        case 1:
            if held != nil { MirroredPointer.place(p, in: picture, dragging: true) }
        default:
            guard held != nil else { return }
            MirroredPointer.place(p, in: picture)
            cancel()
        }
    }

    @objc private func hovered(_ g: UIHoverGestureRecognizer) {
        guard g.state == .began || g.state == .changed, held == nil, let view = g.view else { return }
        let picture = picture()
        guard picture.width > 0, MirroredPointer.owns() else { return }
        MirroredPointer.hovered(g.location(in: view), in: picture)
    }

    @objc private func scrolled(_ g: UIPanGestureRecognizer) {
        guard g.state == .began || g.state == .changed else {
            scrollAt = nil
            return
        }
        let t = g.translation(in: g.view)
        g.setTranslation(.zero, in: g.view)
        // A mouse device that moves the pointer sends its own scroll through GameController.
        let mouse = HardwareMouse.shared.hasPointer
        let (h, v) = mouse ? (0, 0) : units.hiRes(dx: t.x, dy: t.y, scale: HardwareMouse.scrollScale)
        // The wheel turns what is under the Mac's pointer. A drag has the place already.
        let at = g.location(in: g.view), picture = picture()
        let placed = !mouse && held == nil && at != scrollAt && TouchMapping.startsInside(at, picture) && MirroredPointer.owns()
        if placed {
            scrollAt = at
            MirroredPointer.place(at, in: picture)
        }
        if scrollsLogged < 24 {
            scrollsLogged += 1
            TuxLog.log("input", "pointer scroll at \(Int(at.x)),\(Int(at.y))\(placed ? ", placed" : ""): \(t.x), \(t.y); a mouse device has the pointer: \(mouse); hi-res: \(h), \(v)")
        }
        if h != 0 || v != 0 { tux_vm_mouse_scroll(h, v) }
    }
}
