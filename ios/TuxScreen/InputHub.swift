// SPDX-License-Identifier: GPL-2.0-or-later
import GameController
import UIKit

/// Finger touches as link messages.
final class LinkTouchSink: TouchSink {
    private let send: (LinkMessage) -> Void

    init(send: @escaping (LinkMessage) -> Void) { self.send = send }

    func touch(slot: Int, phase: Int, x: Int, y: Int) {
        send(.touch(slot: UInt8(clamping: slot), phase: UInt8(clamping: phase), x: UInt16(clamping: x), y: UInt16(clamping: y)))
    }

    func touchFrame() { send(.touchFrame) }
    func touchCancel() { send(.touchCancel) }
}

/// A mouse and a keyboard as link messages, while the picture is on screen. Main thread only.
/// Moves go out at most once per display frame. With the pointer lock held, GCMouse gives relative moves.
/// With no lock, relative moves stop and the system pointer position is sent as touch slot 9 while the left button is down.
/// Other buttons still go in the mask. Slot 9 can clash with a tenth finger. This path is not tested on a device.
@MainActor
final class InputHub {
    static let fallbackSlot: UInt8 = 9

    private let send: (LinkMessage) -> Void
    private var mouse = MouseCoalescer()
    private var keys = KeyState()
    private var scroll = ScrollConverter()
    private var rawButtons: UInt8 = 0
    private var mice: [GCMouse] = []
    private var keyboards: [GCKeyboard] = []
    private var observers: [NSObjectProtocol] = []
    private var link: CADisplayLink?
    private var linkTarget: LinkTarget?
    private var attached = false
    private var fallbackDown = false
    private var pointer: (x: Int, y: Int)?
    private weak var scene: UIWindowScene?

    init(send: @escaping (LinkMessage) -> Void) { self.send = send }

    var lockHeld: Bool { scene?.pointerLockState?.isLocked == true }

    /// The scene whose pointer lock state counts.
    func use(scene: UIWindowScene?) {
        self.scene = scene
        buttonsChanged()
    }

    func attach() {
        guard !attached else { return }
        attached = true
        scroll = ScrollConverter()
        let target = LinkTarget { [weak self] in MainActor.assumeIsolated { self?.tick() } }
        let l = CADisplayLink(target: target, selector: #selector(LinkTarget.fire))
        l.isPaused = true
        l.add(to: .main, forMode: .common)
        link = l
        linkTarget = target
        GCMouse.mice().forEach { attach(mouse: $0) }
        if let k = GCKeyboard.coalesced { attach(keyboard: k) }
        let center = NotificationCenter.default
        observers = [
            center.addObserver(forName: .GCMouseDidConnect, object: nil, queue: .main) { [weak self] n in
                guard let m = n.object as? GCMouse else { return }
                MainActor.assumeIsolated { self?.attach(mouse: m) }
            },
            center.addObserver(forName: .GCMouseDidDisconnect, object: nil, queue: .main) { [weak self] n in
                guard let m = n.object as? GCMouse else { return }
                MainActor.assumeIsolated {
                    self?.mice.removeAll { $0 === m }
                    // The button state is the sum of the devices still attached.
                    self?.rawButtons = 0
                    self?.mice.forEach { self?.readButtons($0) }
                    self?.buttonsChanged()
                }
            },
            center.addObserver(forName: .GCKeyboardDidConnect, object: nil, queue: .main) { [weak self] n in
                guard let k = n.object as? GCKeyboard else { return }
                MainActor.assumeIsolated { self?.attach(keyboard: k) }
            },
            center.addObserver(forName: UIPointerLockState.didChangeNotification, object: nil, queue: .main) { [weak self] _ in
                MainActor.assumeIsolated { self?.buttonsChanged() }
            },
        ]
    }

    /// Lets go of every key and button, and stops listening.
    func detach() {
        guard attached else { return }
        releaseAll()
        attached = false
        observers.forEach(NotificationCenter.default.removeObserver)
        observers = []
        for m in mice { Self.clear(m) }
        mice = []
        for k in keyboards { k.keyboardInput?.keyChangedHandler = nil }
        keyboards = []
        link?.invalidate()
        link = nil
        linkTarget = nil
    }

    /// Send up events for every held key and button. For resign-active, disconnect and disappear.
    func releaseAll() {
        for usage in keys.releaseAll() { send(.key(usage: usage, down: false)) }
        rawButtons = 0
        endFallback()
        for m in mouse.setButtons(0) { send(m) }
        mouse.reset()
    }

    // MARK: keys

    /// UIKit key presses. Used only when no GCKeyboard is present, so a key is never sent twice.
    func press(usage raw: Int, down: Bool) {
        guard GCKeyboard.coalesced == nil else { return }
        key(raw, down)
    }

    private func key(_ raw: Int, _ down: Bool) {
        guard attached, raw >= 0x04, raw <= 0xE7 else { return }
        let usage = UInt8(raw)
        if down ? keys.press(usage) : keys.release(usage) { send(.key(usage: usage, down: down)) }
    }

    private func attach(keyboard k: GCKeyboard) {
        guard !keyboards.contains(where: { $0 === k }), let input = k.keyboardInput else { return }
        keyboards.append(k)
        input.keyChangedHandler = { [weak self] _, _, code, pressed in
            MainActor.assumeIsolated { self?.key(code.rawValue, pressed) }
        }
    }

    // MARK: mouse

    private func attach(mouse m: GCMouse, tries: Int = 0) {
        guard !mice.contains(where: { $0 === m }) else { return }
        guard let input = m.mouseInput else {
            // A new device can come before its input profile does.
            if tries < 5 {
                DispatchQueue.main.asyncAfter(deadline: .now() + 0.05) { [weak self] in
                    MainActor.assumeIsolated { self?.attach(mouse: m, tries: tries + 1) }
                }
            }
            return
        }
        mice.append(m)
        input.mouseMovedHandler = { [weak self] _, dx, dy in MainActor.assumeIsolated { self?.moved(dx, dy) } }
        let changed: (GCControllerButtonInput, Float, Bool) -> Void = { [weak self] _, _, _ in
            MainActor.assumeIsolated {
                guard let self else { return }
                self.rawButtons = 0
                self.mice.forEach { self.readButtons($0) }
                self.buttonsChanged()
            }
        }
        input.leftButton.pressedChangedHandler = changed
        input.rightButton?.pressedChangedHandler = changed
        input.middleButton?.pressedChangedHandler = changed
        // The first two extra buttons are back and forward, as USB lists them.
        input.auxiliaryButtons?.prefix(2).forEach { $0.pressedChangedHandler = changed }
        input.scroll.valueChangedHandler = { [weak self] _, first, second in
            MainActor.assumeIsolated { self?.scrolled(first, second) }
        }
        mice.forEach { readButtons($0) }
        buttonsChanged()
    }

    private static func clear(_ m: GCMouse) {
        guard let input = m.mouseInput else { return }
        input.mouseMovedHandler = nil
        input.leftButton.pressedChangedHandler = nil
        input.rightButton?.pressedChangedHandler = nil
        input.middleButton?.pressedChangedHandler = nil
        input.auxiliaryButtons?.forEach { $0.pressedChangedHandler = nil }
        input.scroll.valueChangedHandler = nil
    }

    /// Adds this device's pressed buttons to the mask.
    private func readButtons(_ m: GCMouse) {
        guard let input = m.mouseInput else { return }
        if input.leftButton.isPressed { rawButtons |= 1 }
        if input.rightButton?.isPressed == true { rawButtons |= 2 }
        if input.middleButton?.isPressed == true { rawButtons |= 4 }
        for (i, b) in (input.auxiliaryButtons ?? []).prefix(2).enumerated() where b.isPressed { rawButtons |= UInt8(8 << i) }
    }

    /// GameController's Y runs upward, the guest's runs down.
    private func moved(_ dx: Float, _ dy: Float) {
        guard attached, lockHeld else { return }
        mouse.move(dx: dx, dy: -dy)
        wake()
    }

    private func scrolled(_ first: Float, _ second: Float) {
        guard attached else { return }
        let (h, v) = scroll.hiRes(first, second)
        guard h != 0 || v != 0 else { return }
        mouse.scroll(wheel: Int(v), pan: Int(h))
        wake()
    }

    /// The mask the phone gets: with no lock the left button is the fallback touch, not a button.
    private func buttonsChanged() {
        guard attached else { return }
        let locked = lockHeld
        let effective = locked ? rawButtons : rawButtons & ~1
        for m in mouse.setButtons(effective) { send(m) }
        if !locked, rawButtons & 1 != 0 { beginFallback() } else { endFallback() }
    }

    private func wake() { link?.isPaused = false }

    private func tick() {
        for m in mouse.flush() { send(m) }
        if !mouse.hasPending { link?.isPaused = true }
    }

    // MARK: pointer fallback

    /// The system pointer's place in the picture, 0...32767. Sent as slot 9 while the fallback is down.
    func pointerMoved(x: Int, y: Int) {
        pointer = (x, y)
        guard fallbackDown else { return }
        send(.touch(slot: Self.fallbackSlot, phase: 1, x: UInt16(clamping: x), y: UInt16(clamping: y)))
        send(.touchFrame)
    }

    private func beginFallback() {
        guard !fallbackDown, let p = pointer else { return }
        fallbackDown = true
        send(.touch(slot: Self.fallbackSlot, phase: 0, x: UInt16(clamping: p.x), y: UInt16(clamping: p.y)))
        send(.touchFrame)
    }

    private func endFallback() {
        guard fallbackDown else { return }
        fallbackDown = false
        send(.touch(slot: Self.fallbackSlot, phase: 2, x: 0, y: 0))
        send(.touchFrame)
    }
}

/// CADisplayLink keeps its target alive, so the hub is not the target.
private final class LinkTarget: NSObject {
    private let action: () -> Void
    init(_ action: @escaping () -> Void) { self.action = action }
    @objc func fire() { action() }
}
