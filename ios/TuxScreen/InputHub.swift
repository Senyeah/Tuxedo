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

/// What the owner's settings do to the input before it is sent.
struct InputConfig: Equatable {
    var sendMouse = true
    var sendKeyboard = true
    var pointerSpeed = PointerSpeed.normal
    var reverseScroll = true
    /// The wheel is on the first axis of GameController's scroll.
    var swapsAxes = true
    /// The settings panel is open: nothing goes to the guest.
    var paused = false

    var mouseOn: Bool { sendMouse && !paused }
    var keyboardOn: Bool { sendKeyboard && !paused }
}

/// A mouse and a keyboard as link messages, while the picture is on screen. Main thread only.
/// Moves go out at most once per display frame. With the pointer lock held, GCMouse gives relative moves.
/// With no lock, relative moves stop and the system pointer position is sent as touch slot 9 while the left button is down.
/// Other buttons still go in the mask. Slot 9 can clash with a tenth finger. This path is not tested on a device.
@MainActor
final class InputHub {

    private let send: (LinkMessage) -> Void
    private var mouse = MouseCoalescer()
    private var keys = KeyState()
    private var scroll = ScrollConverter(swapsAxes: true) // this mouse API gives the wheel on its first axis
    private(set) var config = InputConfig()
    /// GameController's vertical scroll value, for learning iPadOS's direction. Also called while the mouse is not sent.
    var onVerticalScroll: ((Float) -> Void)?
    private var rawButtons: UInt8 = 0
    /// The buttons that the on-screen trackpad holds (bit 0 left, 1 right). They join the mouse's own.
    private var padButtons: UInt8 = 0
    private var mice: [GCMouse] = []
    private var moves = 0
    private var scrolls = 0
    private var lastLock: Bool?
    private var keyboards: [GCKeyboard] = []
    private var observers: [NSObjectProtocol] = []
    private var link: CADisplayLink?
    private var linkTarget: LinkTarget?
    private var attached = false
    private weak var scene: UIWindowScene?

    init(send: @escaping (LinkMessage) -> Void) { self.send = send }

    /// Applies the owner's settings at once. What a switch turns off is released first.
    func apply(_ c: InputConfig) {
        let old = config
        guard c != old else { return }
        if old.mouseOn, !c.mouseOn { releaseMouse() }
        if old.keyboardOn, !c.keyboardOn { releaseKeys() }
        config = c
        if old.swapsAxes != c.swapsAxes { scroll = ScrollConverter(swapsAxes: c.swapsAxes) }
        if !old.mouseOn, c.mouseOn { buttonsChanged() }
        ScreenLog.log("input", "config mouse=\(c.mouseOn) keyboard=\(c.keyboardOn) speed=\(c.pointerSpeed) reverseScroll=\(c.reverseScroll) swapAxes=\(c.swapsAxes) paused=\(c.paused)")
    }

    var lockHeld: Bool { scene?.pointerLockState?.isLocked == true }

    /// The scene whose pointer lock state counts.
    func use(scene: UIWindowScene?) {
        self.scene = scene
        buttonsChanged()
    }

    func attach() {
        guard !attached else { return }
        attached = true
        scroll = ScrollConverter(swapsAxes: config.swapsAxes)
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
        releaseKeys()
        rawButtons = 0
        padButtons = 0
        releaseMouse()
    }

    private func releaseKeys() {
        for usage in keys.releaseAll() { send(.key(usage: usage, down: false)) }
    }

    /// Buttons up in the guest. The physical state stays: a button still held goes again when the mouse is sent.
    private func releaseMouse() {
        for m in mouse.setButtons(0) { send(m) }
        mouse.reset()
    }

    // MARK: keys

    /// UIKit key presses. Used only when no GCKeyboard is present, so a key is never sent twice.
    func press(usage raw: Int, down: Bool) {
        guard GCKeyboard.coalesced == nil else { return }
        key(raw, down)
    }

    /// A key of the on-screen keyboard: shift, the key, up again. The guest has its own layout.
    func type(usage: UInt8, shift: Bool) {
        guard attached, config.keyboardOn else { return }
        if shift { key(Int(KeyText.shift), true) }
        key(Int(usage), true)
        key(Int(usage), false)
        if shift { key(Int(KeyText.shift), false) }
    }

    private func key(_ raw: Int, _ down: Bool) {
        guard attached, raw >= 0x04, raw <= 0xE7, !down || config.keyboardOn else { return }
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
        ScreenLog.log("mouse", "attached \(m.vendorName ?? "mouse") mice=\(mice.count) lock=\(lockHeld)")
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
        guard attached, config.mouseOn else { return }
        moves += 1
        mouse.move(dx: dx * config.pointerSpeed, dy: -dy * config.pointerSpeed)
        wake()
    }

    private func scrolled(_ first: Float, _ second: Float) {
        guard attached else { return }
        onVerticalScroll?(config.swapsAxes ? first : second)
        guard config.mouseOn else { return }
        let (h, v) = scroll.hiRes(first, second, reverse: config.reverseScroll)
        scrolls += 1
        if scrolls <= 5 { ScreenLog.log("mouse", "scroll raw=(\(first),\(second)) sent wheel=\(v) pan=\(h) reverse=\(config.reverseScroll)") }
        guard h != 0 || v != 0 else { return }
        mouse.scroll(wheel: Int(v), pan: Int(h))
        wake()
    }

    /// The guest has a USB mouse for this one: every move and button goes to it, with or without the pointer lock.
    private func buttonsChanged() {
        guard attached else { return }
        let mask = (config.mouseOn ? rawButtons : 0) | (config.paused ? 0 : padButtons)
        for m in mouse.setButtons(mask) { send(m) }
        if lockHeld != lastLock {
            lastLock = lockHeld
            ScreenLog.log("mouse", "pointer lock \(lockHeld ? "held" : "not held") mice=\(mice.count) moves=\(moves)")
        }
    }

    private func wake() { link?.isPaused = false }

    private func tick() {
        for m in mouse.flush() { send(m) }
        if !mouse.hasPending { link?.isPaused = true }
    }

    // MARK: the on-screen trackpad

    /// Moves in guest pixels, y down. The trackpad has applied the pointer speed already. It works with the mouse not sent:
    /// with the picture on a display, it is the only way to point by touch.
    func padMove(dx: Float, dy: Float) {
        guard attached, !config.paused else { return }
        mouse.move(dx: dx, dy: dy)
        wake()
    }

    /// 1/120 steps, up and right positive.
    func padScroll(wheel: Int, pan: Int) {
        guard attached, !config.paused else { return }
        mouse.scroll(wheel: wheel, pan: pan)
        wake()
    }

    func padButton(mask: UInt8, down: Bool) {
        if down { padButtons |= mask } else { padButtons &= ~mask }
        buttonsChanged()
    }

    /// The trackpad's buttons go up, and with them what the trackpad holds.
    func releasePad() {
        guard padButtons != 0 else { return }
        padButtons = 0
        buttonsChanged()
    }

    /// The system pointer's place in the picture. Not sent: the mouse is relative.
    func pointerMoved(x: Int, y: Int) {}
}

/// CADisplayLink keeps its target alive, so the hub is not the target.
private final class LinkTarget: NSObject {
    private let action: () -> Void
    init(_ action: @escaping () -> Void) { self.action = action }
    @objc func fire() { action() }
}
