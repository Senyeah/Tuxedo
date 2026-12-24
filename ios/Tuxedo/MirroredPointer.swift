// SPDX-License-Identifier: GPL-2.0-or-later
import UIKit

/// The Mac's pointer in iPhone Mirroring. With no mouse device behind it, its clicks and scrolls come only as
/// UIKit's events: a click is a contact on the guest's touchscreen at its place, and a scroll turns the guest's wheel.
enum MirroredPointer {
    private static var logged = 0

    static func click(secondary: Bool) -> PointerClick.Verdict {
        let mice = HardwareMouse.shared.attached, locked = PointerLock.locked
        let verdict = PointerClick.verdict(secondary: secondary, mouseAttached: mice > 0, locked: locked)
        if logged < 40 {
            if logged == 0 { logScene() }
            logged += 1
            let what: String
            switch verdict {
            case .contact: what = "a contact"
            case .notSent(let why): what = "not sent, \(why)"
            }
            TuxLog.log("input", "pointer click: secondary \(secondary), \(mice) mouse devices, lock \(locked ? "on" : "off"): \(what)")
        }
        return verdict
    }

    /// What tells a mirrored session from the phone in the hand, for the owner's log.
    private static func logScene() {
        guard let scene = UIApplication.shared.connectedScenes.compactMap({ $0 as? UIWindowScene }).first else { return }
        let size = scene.windows.first?.bounds.size ?? .zero
        TuxLog.log("input", "pointer scene: orientation \(scene.interfaceOrientation.rawValue), window \(Int(size.width))x\(Int(size.height)), capture \(scene.traitCollection.sceneCaptureState.rawValue)")
    }
}

/// A wheel or trackpad scroll as UIKit turns it, for a pointer with no mouse device. It takes no finger.
final class PointerScrollInput: NSObject {
    private let pan = UIPanGestureRecognizer()
    private var units = PointerScroll()
    private var logged = 0

    func attach(to view: UIView) {
        pan.allowedScrollTypesMask = .all
        pan.allowedTouchTypes = []
        pan.cancelsTouchesInView = false
        pan.delaysTouchesBegan = false
        pan.delaysTouchesEnded = false
        pan.addTarget(self, action: #selector(scrolled(_:)))
        view.addGestureRecognizer(pan)
    }

    @objc private func scrolled(_ g: UIPanGestureRecognizer) {
        guard g.state == .began || g.state == .changed else { return }
        let t = g.translation(in: g.view)
        g.setTranslation(.zero, in: g.view)
        // A mouse device sends its own scroll through GameController.
        let mice = HardwareMouse.shared.attached
        let (h, v) = mice > 0 ? (0, 0) : units.hiRes(dx: t.x, dy: t.y, scale: HardwareMouse.scrollScale)
        if logged < 24 {
            logged += 1
            TuxLog.log("input", "pointer scroll: \(t.x), \(t.y); \(mice) mouse devices; hi-res: \(h), \(v)")
        }
        if h != 0 || v != 0 { tux_vm_mouse_scroll(h, v) }
    }
}
