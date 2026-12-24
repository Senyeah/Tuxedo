// SPDX-License-Identifier: GPL-2.0-or-later
import SwiftUI
import UIKit
import GameController

/// What this device is, for what the app says and suggests.
enum Device {
    static let isPad = UIDevice.current.userInterfaceIdiom == .pad
    static let name = isPad ? "iPad" : "iPhone"

    /// A guest screen that fills this device on its side: 1920 wide, as tall as the shape asks. iPads and
    /// squarer phones (iPhone Duo, about 1.46:1) would get bars above and below at 16:9. Phones wider
    /// than 16:9 come out at 1920×1080, as before.
    static var fittingScreen: (width: Int, height: Int) {
        let size = UIScreen.main.bounds.size
        let shape = max(size.width, size.height) / max(min(size.width, size.height), 1)
        return (1920, min(max(Int((1920 / shape / 8).rounded()) * 8, 1080), 1440))
    }

    /// Preserve the iPad's shape while reducing the virtual GPU's pixel work.
    static var performanceScreen: (width: Int, height: Int) {
        let fit = fittingScreen
        return (1600, Int((Double(fit.height) * 5 / 6 / 8).rounded()) * 8)
    }

    /// How much memory to suggest for a new machine: what leaves this device room for iOS.
    static var suggestedRAMGB: Int {
        let mb = ProcessInfo.processInfo.physicalMemory >> 20
        // m4 fork: an 8 GB iPad (7.4 GB usable) thrashes and kills the guest at 6 GB: 16 GB devices only.
        return mb >= 14_000 ? 8 : mb >= 10_000 ? 6 : 4
    }

    /// What a choice risks on this device, if anything.
    static func memoryNote(mb: Int) -> String? {
        mb > suggestedRAMGB * 1024 ? "Above \(suggestedRAMGB) GB, jetsam can kill Tuxedo under load on this \(name)." : nil
    }

    /// The virtual CPU offers Armv8.5 instructions (core/sysreg.c), and Linux uses them. They run as
    /// they are, so the chip needs them too: A14, M1 and later, which is iPhone13,x and iPad13,x up.
    static let chipTooOld: Bool = {
        let model = TuxLog.deviceModel
        guard model.hasPrefix("iPhone") || model.hasPrefix("iPad"),
              let major = Int(model.drop { !$0.isNumber }.prefix { $0.isNumber }) else { return false }
        return major < 13
    }()

    static let chipTooOldText = "The Armv8.5 instructions of the guest CPU need an A14, an M1 or later. This \(name) has an older chip."
}

/// A keyboard attached to the device. iOS reports each key going down and coming up by its HID usage,
/// which is what the guest's USB keyboard sends, so every key and modifier goes straight across.
enum HardwareKeys {
    private static var held: Set<UInt8> = []
    private static var lastKey: CFTimeInterval = 0

    /// With the on-screen keyboard's view holding the keyboard, iOS may also offer a hardware key as
    /// text, and again as it repeats. The guest has the key already, and repeats it itself.
    static var keyJustPressed: Bool {
        held.contains { $0 < 0xe0 } || CACurrentMediaTime() - lastKey < 0.1
    }

    /// Sends the presses that are keys, and returns the rest.
    static func send(_ presses: Set<UIPress>, down: Bool) -> Set<UIPress> {
        var rest = Set<UIPress>()
        // A chord can arrive in one unordered Set. Press modifiers first and
        // release them last so the guest sees the intended shortcut.
        let ordered = presses.sorted { a, b in
            let aCode = a.key?.keyCode.rawValue ?? 0
            let bCode = b.key?.keyCode.rawValue ?? 0
            let aModifier = (0xe0...0xe7).contains(aCode)
            let bModifier = (0xe0...0xe7).contains(bCode)
            if aModifier != bModifier { return down ? aModifier : !aModifier }
            return aCode < bCode
        }
        for press in ordered {
            guard let raw = press.key?.keyCode.rawValue, raw >= 0x04, raw <= 0xe7 else {
                rest.insert(press)
                continue
            }
            let usage = UInt8(raw)
            tux_vm_key_hid(usage, down ? 1 : 0)
            if usage < 0xe0 { lastKey = CACurrentMediaTime() }
            if down {
                held.insert(usage)
            } else {
                held.remove(usage)
                if usage < 0xe0 { StickyKeys.shared.used() } // one key after a tap on ⌃, ⌥ or ⌘
            }
        }
        return rest
    }

    /// iPadOS can keep a key's release when it takes over, as it does for ⌘-Tab: the guest must not
    /// go on thinking the key is down.
    static func releaseAll() {
        for usage in held { tux_vm_key_hid(usage, 0) }
        held.removeAll()
    }
}

/// Asks iPadOS to hand the pointer over, so a trackpad or mouse drives only the guest's pointer. It does
/// that only for an app filling the screen. SwiftUI has no way to ask, so the answer is added to the
/// class of the window's root view controller, which is who iPadOS asks.
enum PointerLock {
    private static var wanted = false
    private static var patched: Set<ObjectIdentifier> = []
    private static var asked = false // an iPhone may never ask

    /// UIKit alone has the pointer, as in iPhone Mirroring: a lock would hold it in one place.
    static var pointerFree = false {
        didSet { if pointerFree != oldValue { set(session) } }
    }
    private static var session = false

    static func set(_ on: Bool) {
        session = on
        wanted = on && !pointerFree
        let phone = !Device.isPad && PhonePointerLock.install()
        let windows = UIApplication.shared.connectedScenes.compactMap { $0 as? UIWindowScene }.flatMap(\.windows)
        for window in windows {
            guard let root = window.rootViewController else { continue }
            let kind: AnyClass = type(of: root)
            if patched.insert(ObjectIdentifier(kind)).inserted {
                let answer: @convention(block) (UIViewController) -> Bool = { _ in
                    if !asked { asked = true; TuxLog.log("input", "pointer lock: UIKit asked, answer \(wanted)") }
                    return wanted
                }
                class_replaceMethod(kind, #selector(getter: UIViewController.prefersPointerLocked), imp_implementationWithBlock(answer), "B@:")
            }
            root.setNeedsUpdateOfPrefersPointerLocked()
            if phone { PhonePointerLock.update(window.windowScene, wanted: wanted) }
        }
    }

    static var locked: Bool {
        UIApplication.shared.connectedScenes.contains { $0.pointerLockState?.isLocked == true }
    }

    /// iPadOS only locks the pointer to an app that fills the screen: in a window (Stage Manager, or iPadOS 26's windows)
    /// the request is ignored and the system pointer stays separate from the guest's (#18). An iPhone app is always full
    /// screen, so the hint is for iPad only.
    static var refused: Bool {
        guard Device.isPad, wanted, GCMouse.current != nil else { return false }
        let scenes = UIApplication.shared.connectedScenes.compactMap { $0 as? UIWindowScene }.filter { $0.activationState == .foregroundActive }
        return !scenes.isEmpty && !scenes.contains { $0.pointerLockState?.isLocked == true }
    }
}

/// Pointer lock on an iPhone (private API, docs/mouse-capture-ios.md). UIKit gives a scene its lock state only on an
/// iPad or a Mac (`_UIPointerLockStateIsAvailableForScene` tests the idiom), so an iPhone app never sends the request.
/// The iOS 27 shell grants the request when it arrives. This gives the app's scene its lock state.
enum PhonePointerLock {
    static let offKey = "tux.mouse.phoneLockOff"
    private static let componentKey = "_UIPointerLockStateSceneComponentKey"
    private static let find = NSSelectorFromString("_sceneComponentForKey:")
    private static let register = NSSelectorFromString("_registerSceneComponent:forKey:")
    private static var installed: Bool?
    private static var sent: Bool?

    private typealias Alloc = @convention(c) (AnyClass, Selector) -> Unmanaged<AnyObject>?
    private typealias Init = @convention(c) (Unmanaged<AnyObject>, Selector, UIScene) -> Unmanaged<AnyObject>?
    private typealias SetStatus = @convention(c) (NSObject, Selector, Int) -> Void // 1 is _UIPointerLockStatusLocked

    static func install() -> Bool {
        if let installed { return installed }
        let on = !UserDefaults.standard.bool(forKey: offKey) && replaceGetter()
        installed = on
        TuxLog.log("input", "pointer lock: iPhone path \(on ? "on" : "off")")
        return on
    }

    private static func replaceGetter() -> Bool {
        let kind: AnyClass = UIPointerLockState.self
        let alloc = NSSelectorFromString("alloc"), make = NSSelectorFromString("initWithScene:")
        guard UIScene.instancesRespond(to: find), UIScene.instancesRespond(to: register),
              kind.instancesRespond(to: make),
              let getter = class_getInstanceMethod(UIScene.self, #selector(getter: UIScene.pointerLockState)),
              let allocMethod = class_getClassMethod(kind, alloc), let makeMethod = class_getInstanceMethod(kind, make) else { return false }
        let allocate = unsafeBitCast(method_getImplementation(allocMethod), to: Alloc.self)
        let initialize = unsafeBitCast(method_getImplementation(makeMethod), to: Init.self)
        let answer: @convention(block) (UIScene) -> AnyObject? = { scene in
            // The same scenes as UIKit's test, without the idiom.
            guard let window = scene as? UIWindowScene, window.session.role == .windowApplication else { return nil }
            if let have = scene.perform(find, with: componentKey)?.takeUnretainedValue() { return have }
            guard let raw = allocate(kind, alloc), let state = initialize(raw, make, scene)?.takeRetainedValue() else { return nil }
            scene.perform(register, with: state, with: componentKey)
            return state
        }
        method_setImplementation(getter, imp_implementationWithBlock(answer))
        return true
    }

    /// UIKit's own path from `prefersPointerLocked` has the idiom test in three more places, so the preference goes
    /// into the scene's client settings directly. The answer comes back through the lock state above.
    static func update(_ scene: UIWindowScene?, wanted: Bool) {
        let fbs = NSSelectorFromString("_FBSScene"), change = NSSelectorFromString("updateUIClientSettingsWithBlock:")
        let put = NSSelectorFromString("setPreferredPointerLockStatus:")
        guard let scene, scene.session.role == .windowApplication, scene.pointerLockState != nil, scene.responds(to: fbs),
              let target = scene.perform(fbs)?.takeUnretainedValue(), target.responds(to: change) else { return }
        let block: @convention(block) (NSObject) -> Void = { settings in
            guard settings.responds(to: put) else { return }
            unsafeBitCast(settings.method(for: put), to: SetStatus.self)(settings, put, wanted ? 1 : 0)
        }
        _ = target.perform(change, with: unsafeBitCast(block, to: AnyObject.self))
        if sent != wanted { sent = wanted; TuxLog.log("input", "pointer lock: iPhone asks for \(wanted ? "locked" : "unlocked")") }
    }
}

/// A Magic Keyboard's trackpad or a mouse, while a machine is running. GameController gives the raw motion,
/// which the guest then accelerates as it would for its own mouse.
final class HardwareMouse {
    static let shared = HardwareMouse()
    static let speedKey = "tux.mouse.speed"
    static let reverseKey = "tux.mouse.reverse"
    static let scrollSpeedKey = "tux.mouse.scrollSpeed"

    private var observers: [NSObjectProtocol] = []
    private var mice: [GCMouse] = []
    private var buttons = PhysicalMouseButtons(swapsRightAndMiddle: false)
    private var buttonsLogged = 0
    private var restX: Float = 0, restY: Float = 0
    private var speed: Float = 1
    private var reverse = false
    private var scrollsLogged = 0 // the first few, to see what a device's raw values look like
    private var movesLogged = 0, movesSince = 0, lastMoveLog = Date()
    private var sumX: Float = 0, sumY: Float = 0, zeroMoves = 0
    private var edge = EdgePush()
    private var locked = false
    private var pushed = 0
    private var scroll = MouseScroll()

    private var owner = PointerOwner()
    /// Connected mouse devices, also one that never sends an event.
    var attached: Int { mice.count }
    /// A mouse device moved the pointer: its buttons and scroll come through GameController.
    var hasPointer: Bool { owner.mouseHasPointer }
    private var unmovedLogged = 0

    private func movedPointer(_ device: Int, _ name: String) {
        guard owner.mouseMoved(device) else { return }
        TuxLog.log("input", "pointer: a mouse device has it (\(name))")
        PointerLock.pointerFree = false
        locked = PointerLock.locked
        MirroredPointer.mouseTookOver()
    }

    /// Settings > Mouse > Scroll Speed, for each kind of scroll.
    static var scrollScale: Float {
        let defaults = UserDefaults.standard
        let configured = defaults.object(forKey: scrollSpeedKey) == nil ? 0.3 : defaults.double(forKey: scrollSpeedKey)
        return Float(configured.isFinite ? min(max(configured, 0.1), 1.5) : 0.3)
    }

    func start() {
        stopObserving() // SessionView can start it twice
        let defaults = UserDefaults.standard
        speed = defaults.object(forKey: Self.speedKey) == nil ? 1 : Float(defaults.double(forKey: Self.speedKey))
        reverse = defaults.bool(forKey: Self.reverseKey)
        releaseButtons()
        owner.reset()
        MirroredPointer.sessionStarted()
        unmovedLogged = 0
        PointerLock.pointerFree = false
        let swapButtons = defaults.bool(forKey: PhysicalMouseButtons.swapKey)
        buttons = PhysicalMouseButtons(swapsRightAndMiddle: swapButtons)
        buttonsLogged = 0
        TuxLog.log("input", "physical mouse: swap right/middle \(swapButtons ? "on" : "off")")
        TuxLog.log("input", "AssistiveTouch \(UIAccessibility.isAssistiveTouchRunning ? "on" : "off"), idiom \(UIDevice.current.userInterfaceIdiom.rawValue)")
        movesLogged = 0
        movesSince = 0
        scroll = MouseScroll(swapsAxes: defaults.bool(forKey: MouseScroll.swapKey))
        GCMouse.mice().forEach { attach($0) }
        observers.append(NotificationCenter.default.addObserver(forName: .GCMouseDidConnect, object: nil, queue: .main) { [weak self] note in
            if let mouse = note.object as? GCMouse { self?.attach(mouse) }
        })
        // AssistiveTouch's pointer comes and goes; it can be current before its connect note arrives.
        observers.append(NotificationCenter.default.addObserver(forName: .GCMouseDidBecomeCurrent, object: nil, queue: .main) { [weak self] note in
            if let mouse = note.object as? GCMouse { self?.attach(mouse) }
        })
        observers.append(NotificationCenter.default.addObserver(forName: .GCMouseDidDisconnect, object: nil, queue: .main) { [weak self] note in
            guard let self, let mouse = note.object as? GCMouse else { return }
            TuxLog.log("input", "mouse gone: \(mouse.vendorName ?? "?")")
            // Only this device's buttons: another device may be in a drag.
            for button in self.buttons.releaseAll(for: Self.key(mouse)) { Self.send(button, false) }
            self.owner.mouseGone(Self.key(mouse))
            self.mice.removeAll { $0 === mouse }
        })
        observers.append(NotificationCenter.default.addObserver(forName: UIPointerLockState.didChangeNotification, object: nil, queue: .main) { [weak self] note in
            // The scene comes in the user info: the notification's object isn't it.
            let scene = note.userInfo?[UIPointerLockState.sceneUserInfoKey] as? UIScene
            let locked = scene?.pointerLockState?.isLocked ?? false
            TuxLog.log("input", "pointer lock: \(locked ? "on" : "off")")
            self?.locked = PointerLock.locked
        })
        edge = EdgePush()
        if !Device.isPad {
            PointerWatch.onPosition = { [weak self] x, y in self?.edge.pointer(x, y, now: CACurrentMediaTime()) }
            PointerWatch.start()
        }
        PointerLock.set(true)
        locked = PointerLock.locked
    }

    func stop() {
        PointerWatch.onPosition = nil
        PointerLock.set(false)
        releaseButtons()
        stopObserving()
    }

    private func stopObserving() {
        observers.forEach(NotificationCenter.default.removeObserver)
        observers.removeAll()
        for mouse in mice {
            guard let input = mouse.mouseInput else { continue }
            input.mouseMovedHandler = nil
            input.leftButton.pressedChangedHandler = nil
            input.rightButton?.pressedChangedHandler = nil
            input.middleButton?.pressedChangedHandler = nil
            input.auxiliaryButtons?.forEach { $0.pressedChangedHandler = nil }
            input.scroll.valueChangedHandler = nil
        }
        mice.removeAll()
    }

    func releaseButtons() {
        for button in buttons.releaseAll() { Self.send(button, false) }
    }

    /// Left and right share the pad's owners, so a pad tap or key during a mouse drag cannot end it.
    private static func send(_ button: Int32, _ down: Bool) {
        guard button < 2 else { return tux_vm_mouse_button(button, down ? 1 : 0) }
        if down { PointerButtons.guest.press(Int(button), by: .mouse) } else { PointerButtons.guest.release(Int(button), by: .mouse) }
    }

    private static func key(_ mouse: GCMouse) -> Int { ObjectIdentifier(mouse).hashValue }

    private func attach(_ mouse: GCMouse, tries: Int = 0) {
        guard !mice.contains(where: { $0 === mouse }) else { return }
        guard let input = mouse.mouseInput else {
            // A new device can come before its input profile does
            if tries < 5 { DispatchQueue.main.asyncAfter(deadline: .now() + 0.05) { [weak self] in self?.attach(mouse, tries: tries + 1) } }
            return
        }
        mice.append(mouse)
        let aux = input.auxiliaryButtons ?? []
        TuxLog.log("input", "mouse: \(mouse.vendorName ?? "?"), right button \(input.rightButton != nil), middle \(input.middleButton != nil), \(aux.count) extra, pressed \(input.leftButton.isPressed) \(input.rightButton?.isPressed ?? false) \(input.middleButton?.isPressed ?? false), try \(tries)")
        let name = mouse.vendorName ?? "?", key = Self.key(mouse)
        input.mouseMovedHandler = { [weak self] _, dx, dy in
            if dx != 0 || dy != 0 { self?.movedPointer(key, name) } // iPhone Mirroring's devices send only zeros
            self?.moved(dx, dy)
        }
        input.leftButton.pressedChangedHandler = { [weak self] _, _, pressed in self?.button(0, pressed, name, key) }
        input.rightButton?.pressedChangedHandler = { [weak self] _, _, pressed in self?.button(1, pressed, name, key) }
        input.middleButton?.pressedChangedHandler = { [weak self] _, _, pressed in self?.button(2, pressed, name, key) }
        // The first two extra buttons are back and forward, as USB lists them; the rest (DPI, profiles) are the mouse's own.
        for (i, extra) in aux.prefix(2).enumerated() {
            let physical = Int32(3 + i)
            extra.pressedChangedHandler = { [weak self] _, _, pressed in self?.button(physical, pressed, name, key) }
        }
        input.scroll.valueChangedHandler = { [weak self] _, first, second in
            guard let self, self.ownsEvent(key, name, "scroll") else { return } // UIKit's scroll has it (MirroredPointerInput)
            self.scrolled(first, second)
        }
        // The press that made AssistiveTouch's device appear came before these handlers
        if input.leftButton.isPressed { button(0, true, name, key) }
        if input.rightButton?.isPressed == true { button(1, true, name, key) }
        if input.middleButton?.isPressed == true { button(2, true, name, key) }
        for (i, extra) in aux.prefix(2).enumerated() where extra.isPressed { button(Int32(3 + i), true, name, key) }
    }

    /// GameController's Y runs upward. What doesn't make a whole step yet waits for the next move.
    private func moved(_ dx: Float, _ dy: Float) {
        pushAtEdge(dx, dy)
        if movesLogged < 40 {
            movesLogged += 1
            TuxLog.log("input", "mouse moved: \(dx), \(dy)")
        } else {
            movesSince += 1
            sumX += abs(dx)
            sumY += abs(dy)
            if dx == 0 && dy == 0 { zeroMoves += 1 }
            if Date().timeIntervalSince(lastMoveLog) >= 1 {
                let h = Trackpad.Surface.lastHover
                if pushed > 0 { // only while an edge push runs, so the log does not grow by a line a second
                    TuxLog.log("input", "mouse moved: \(movesSince) deltas (\(zeroMoves) zero), sum |dx| \(Int(sumX)) |dy| \(Int(sumY)), edge push \(pushed) px, hover \(Int(h.x)),\(Int(h.y))")
                }
                pushed = 0
                movesSince = 0
                sumX = 0
                sumY = 0
                zeroMoves = 0
                lastMoveLog = Date()
            }
        }
        restX += dx * speed
        restY -= dy * speed
        let x = restX.rounded(), y = restY.rounded()
        guard x != 0 || y != 0 else { return }
        restX -= x
        restY -= y
        tux_vm_mouse_move(Int32(x), Int32(y))
    }

    /// Runs for every delta, also the near-zero ones that come while the system pointer is held at an edge.
    private func pushAtEdge(_ dx: Float, _ dy: Float) {
        guard !Device.isPad, !locked, owner.mouseHasPointer else { return } // a locked pointer stays where it was, possibly at an edge
        let (x, y) = edge.motion(Double(dx * speed), Double(-dy * speed), now: CACurrentMediaTime())
        guard x != 0 || y != 0 else { return }
        tux_vm_mouse_move(x, y)
        pushed += Int(abs(x) + abs(y))
    }

    /// A device that has not moved the pointer does not know where it is: UIKit's event for the same click or scroll has the place.
    /// Its other buttons count while hover keeps the guest's pointer at the place. `live` is nil for a left button or a scroll.
    private func ownsEvent(_ device: Int, _ name: String, _ what: String, live: Bool? = nil) -> Bool {
        if owner.has(device) || live == true { return true }
        if unmovedLogged < 12 {
            unmovedLogged += 1
            TuxLog.log("input", "mouse \(what) from \(name) not sent: the device has not moved the pointer")
        }
        return false
    }

    private func button(_ physicalButton: Int32, _ pressed: Bool, _ from: String, _ device: Int) {
        guard ownsEvent(device, from, "button \(physicalButton) \(pressed ? "down" : "up")",
                        live: physicalButton == 0 ? nil : MirroredPointer.placeIsLive) else { return }
        guard let guestButton = buttons.event(physicalButton, pressed: pressed, device: device) else {
            TuxLog.log("input", "physical mouse button: raw=\(physicalButton) \(pressed ? "down" : "up") from \(from) dropped")
            return
        }
        do {
            let h = Trackpad.Surface.lastHover
            TuxLog.log("input", "physical mouse button: raw=\(physicalButton) guest=\(guestButton) \(pressed ? "down" : "up") from \(from), hover \(Int(h.x)),\(Int(h.y))")
        }
        Self.send(guestButton, pressed)
        if !pressed { StickyKeys.shared.used() }
    }

    /// GameController's scroll is a dpad: x first, then y. MouseScroll turns the pair into hi-res wheel units.
    private func scrolled(_ first: Float, _ second: Float) {
        let (horizontal, vertical) = scroll.hiRes(first, second, scale: Self.scrollScale, reverse: reverse)
        if scrollsLogged < 24 {
            scrollsLogged += 1
            TuxLog.log("input", "scroll raw: \(first), \(second); hi-res: \(horizontal), \(vertical)")
        }
        if horizontal != 0 || vertical != 0 { tux_vm_mouse_scroll(horizontal, vertical) }
    }
}
