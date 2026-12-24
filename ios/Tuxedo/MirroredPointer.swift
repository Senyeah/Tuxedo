// SPDX-License-Identifier: GPL-2.0-or-later
import UIKit

/// The Mac's pointer in iPhone Mirroring. Its mouse devices send buttons and no motion, so only UIKit's events have
/// the place: a click is a contact on the guest's touchscreen there, and a scroll turns the guest's wheel.
/// This holds while no mouse device has moved the pointer (PointerOwner).
enum MirroredPointer {
    static let tookOver = Notification.Name("tux.pointer.mouseTookOver")
    private static var logged = 0

    static func click(secondary: Bool, at p: CGPoint) -> PointerClick.Verdict {
        let mouse = HardwareMouse.shared
        let verdict = PointerClick.verdict(secondary: secondary, mouseHasPointer: mouse.hasPointer)
        if logged < 40 {
            if logged == 0 { logScene() }
            logged += 1
            let what: String
            switch verdict {
            case .contact: what = "a contact"
            case .notSent(let why): what = "not sent, \(why)"
            }
            TuxLog.log("input", "pointer click at \(Int(p.x)),\(Int(p.y)): secondary \(secondary), \(mouse.attached) mouse devices, lock \(PointerLock.locked ? "on" : "off"): \(what)")
        }
        if verdict == .contact { PointerLock.pointerFree = true }
        return verdict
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

/// The pointer's events that are not touches, for one surface: a wheel or trackpad scroll as UIKit turns it,
/// and the moment a mouse device takes the pointer over. It takes no finger.
final class MirroredPointerInput: NSObject {
    var onMouseTookOver: (() -> Void)?
    private let pan = UIPanGestureRecognizer()
    private var units = PointerScroll()
    private var logged = 0
    private var observer: NSObjectProtocol?

    func attach(to view: UIView) {
        pan.allowedScrollTypesMask = .all
        pan.allowedTouchTypes = []
        pan.cancelsTouchesInView = false
        pan.delaysTouchesBegan = false
        pan.delaysTouchesEnded = false
        pan.addTarget(self, action: #selector(scrolled(_:)))
        view.addGestureRecognizer(pan)
        observer = NotificationCenter.default.addObserver(forName: MirroredPointer.tookOver, object: nil, queue: .main) { [weak self] _ in
            self?.onMouseTookOver?()
        }
    }

    deinit { if let observer { NotificationCenter.default.removeObserver(observer) } }

    @objc private func scrolled(_ g: UIPanGestureRecognizer) {
        guard g.state == .began || g.state == .changed else { return }
        let t = g.translation(in: g.view)
        g.setTranslation(.zero, in: g.view)
        // A mouse device sends its own scroll through GameController.
        let mouse = HardwareMouse.shared.hasPointer
        let (h, v) = mouse ? (0, 0) : units.hiRes(dx: t.x, dy: t.y, scale: HardwareMouse.scrollScale)
        if logged < 24 {
            logged += 1
            TuxLog.log("input", "pointer scroll: \(t.x), \(t.y); a mouse device has the pointer: \(mouse); hi-res: \(h), \(v)")
        }
        if h != 0 || v != 0 { tux_vm_mouse_scroll(h, v) }
    }
}
