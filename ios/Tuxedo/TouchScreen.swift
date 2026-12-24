// SPDX-License-Identifier: GPL-2.0-or-later
import SwiftUI
import UIKit

/// The Linux picture as a touchscreen (LINUX-PLAN-12): each finger is a contact on the guest's virtio
/// touchscreen, at its place in the picture. Taps, holds and gestures are the guest's to make.
/// Only fingers count: a real trackpad or mouse goes through HardwareMouse, and a pointer that only UIKit has
/// through MirroredPointer. Four fingers still show the session's hidden controls, as on the trackpad.
/// The surface itself is in ios/Shared.
struct TouchScreen: UIViewRepresentable {
    typealias Surface = TouchSurface

    /// The guest picture, in this view's coordinates.
    var guestRect: CGRect
    /// Zoomed in: two fingers move the view by this many points, and one finger still touches Linux.
    var pan: ((CGSize) -> Void)?

    func makeCoordinator() -> MirroredPointerInput { MirroredPointerInput() }

    func makeUIView(context: Context) -> Surface {
        let view = Surface(sink: EngineTouchSink())
        let pointer = context.coordinator
        pointer.attach(to: view)
        pointer.picture = { [weak view] in view?.picture ?? .zero }
        view.onPointer = { [weak pointer] phase, p, secondary in pointer?.touch(phase, at: p, secondary: secondary) }
        var logged = 0
        view.onContactDown = { slot, x, y in
            guard logged < 12 else { return }
            logged += 1
            TuxLog.log("input", "touch: slot \(slot) down at \(x),\(y)")
        }
        view.onReveal = { NotificationCenter.default.post(name: Trackpad.revealTap, object: nil) }
        view.onAllLifted = { StickyKeys.shared.used() }
        return view
    }

    func updateUIView(_ view: Surface, context: Context) {
        view.picture = guestRect
        view.onPan = pan
    }
    static func dismantleUIView(_ view: Surface, coordinator: MirroredPointerInput) {
        view.cancelAll()
        coordinator.cancel()
    }
}

/// The phone's sink: the guest's virtio touchscreen.
final class EngineTouchSink: TouchSink {
    func touch(slot: Int, phase: Int, x: Int, y: Int) { tux_vm_screen_touch(Int32(slot), Int32(phase), Int32(x), Int32(y)) }
    func touchFrame() { tux_vm_screen_touch_frame() }
    func touchCancel() { tux_vm_screen_touch_cancel() }
}
