// SPDX-License-Identifier: GPL-2.0-or-later
import Combine
import SwiftUI
import UIKit

@main
@MainActor
final class AppDelegate: UIResponder, UIApplicationDelegate {
    static let model = ScreenModel()

    func application(_ application: UIApplication, didFinishLaunchingWithOptions launchOptions: [UIApplication.LaunchOptionsKey: Any]? = nil) -> Bool {
        ScreenLog.start()
        return true
    }
}

@MainActor
final class SceneDelegate: UIResponder, UIWindowSceneDelegate {
    var window: UIWindow?

    func scene(_ scene: UIScene, willConnectTo session: UISceneSession, options connectionOptions: UIScene.ConnectionOptions) {
        guard let windowScene = scene as? UIWindowScene else { return }
        let model = AppDelegate.model
        model.use(scene: windowScene)
        Self.pinSize(windowScene, to: windowScene.screen.bounds.size)
        let window = ScreenWindow(windowScene: windowScene)
        window.rootViewController = ScreenHostingController(model: model)
        window.makeKeyAndVisible()
        self.window = window
        report(windowScene, why: "connect")
    }

    func sceneDidBecomeActive(_ scene: UIScene) {
        AppDelegate.model.setActive(true)
        if let s = scene as? UIWindowScene { report(s, why: "active") }
    }

    func sceneWillResignActive(_ scene: UIScene) { AppDelegate.model.setActive(false) }

    @available(iOS 26.0, *)
    func windowScene(_ windowScene: UIWindowScene, didUpdateEffectiveGeometry previousEffectiveGeometry: UIWindowScene.Geometry) {
        report(windowScene, why: "geometry changed")
    }

    /// The smallest chrome the system offers. Whether it shrinks the resize zone is not documented.
    @available(iOS 26.0, *)
    func preferredWindowingControlStyle(for scene: UIWindowScene) -> UIWindowScene.WindowingControlStyle { .minimal }

    private func report(_ scene: UIWindowScene, why: String) {
        AppDelegate.model.windowChanged(WindowReport.make(scene: scene, window: window), why: why)
    }

    /// The scene may not shrink below the screen: with the minimum at the screen size there is nothing to resize to.
    /// A preference, not a promise (UISceneSizeRestrictions). UserDefaults `screen.pinWindow` NO turns it off.
    static func pinSize(_ scene: UIWindowScene, to size: CGSize) {
        guard UserDefaults.standard.object(forKey: "screen.pinWindow") == nil || UserDefaults.standard.bool(forKey: "screen.pinWindow") else { return }
        scene.sizeRestrictions?.minimumSize = size
        ScreenLog.log("window", "minimum size asked: \(Int(size.width))x\(Int(size.height)) restrictions=\(scene.sizeRestrictions == nil ? "nil (not honoured here)" : "set")")
    }
}

/// Every touch on the iPad's window wakes the screen from its dimming, whichever view takes it.
final class ScreenWindow: UIWindow {
    override func sendEvent(_ event: UIEvent) {
        if event.type == .touches { MainActor.assumeIsolated { AppDelegate.model.noteTouch() } }
        super.sendEvent(event)
    }
}

/// The root view controller. UIKit asks it for the pointer lock, the status bar and the home indicator.
final class ScreenHostingController: UIHostingController<RootView> {
    private let model: ScreenModel
    private var changes: AnyCancellable?
    private var observers: [NSObjectProtocol] = []
    private var displayAccessory: Any?
    private var lockRetry: Timer?
    private var lockTries = 0
    /// True for a moment in each retry: iPadOS sees the next request as a change.
    private var lockWithdrawn = false

    @MainActor
    init(model: ScreenModel) {
        self.model = model
        super.init(rootView: RootView(model: model))
        changes = NotificationCenter.default.publisher(for: .tuxScreenChanged).receive(on: DispatchQueue.main).sink { [weak self] _ in
            self?.setNeedsUpdateOfPrefersPointerLocked()
            self?.setNeedsUpdateOfHomeIndicatorAutoHidden()
            self?.setNeedsStatusBarAppearanceUpdate()
            self?.checkLock()
        }
        observers = [UIPointerLockState.didChangeNotification, UIScene.didActivateNotification].map { name in
            NotificationCenter.default.addObserver(forName: name, object: nil, queue: .main) { [weak self] _ in
                MainActor.assumeIsolated { self?.checkLock() }
            }
        }
    }

    @MainActor required dynamic init?(coder aDecoder: NSCoder) { fatalError("made in code") }

    deinit { observers.forEach(NotificationCenter.default.removeObserver) }

    /// From iOS 27 a display's scene comes only to an app that registers this. Earlier systems use Info.plist's entry.
    override func viewDidLoad() {
        super.viewDidLoad()
        guard #available(iOS 27.0, *) else { return }
        let config = UISceneConfiguration(name: "External Display", sessionRole: .windowExternalDisplayNonInteractive)
        config.delegateClass = ExternalDisplaySceneDelegate.self
        let registration = registerSceneAccessory(.externalNonInteractive(sceneConfiguration: config))
        displayAccessory = registration
        ScreenLog.log("display", "scene accessory registered for a display: available=\(registration.isAvailable) enabled=\(registration.isEnabled)")
    }

    /// The new screen size is known here, before the scene changes. Pin only while the window fills the screen.
    override func viewWillTransition(to size: CGSize, with coordinator: UIViewControllerTransitionCoordinator) {
        super.viewWillTransition(to: size, with: coordinator)
        guard let scene = view.window?.windowScene, MainActor.assumeIsolated({ model.windowFillsScreen }) else { return }
        let now = scene.screen.bounds.size
        let sameShape = (size.width > size.height) == (now.width > now.height)
        SceneDelegate.pinSize(scene, to: sameShape ? now : CGSize(width: now.height, height: now.width))
    }

    /// UserDefaults `screen.lockOrientation` YES asks the system to lock the orientation while the scene is the size of the screen.
    @available(iOS 26.0, *)
    override var prefersInterfaceOrientationLocked: Bool { UserDefaults.standard.bool(forKey: "screen.lockOrientation") }

    override var prefersStatusBarHidden: Bool { true }
    override var prefersHomeIndicatorAutoHidden: Bool { true }
    override var preferredScreenEdgesDeferringSystemGestures: UIRectEdge { .all }
    override var prefersPointerLocked: Bool { wantsLock && !lockWithdrawn }

    private var wantsLock: Bool { MainActor.assumeIsolated { model.screen == .picture && model.settings.sendMouse && !model.settingsOpen } }

    // MARK: pointer lock retry

    /// Runs the retry timer only while the lock is wanted and iPadOS does not give it.
    private func checkLock() {
        let scene = view.window?.windowScene
        let held = scene?.pointerLockState?.isLocked == true
        guard PointerLockRetry.needed(wanted: wantsLock, held: held, active: scene?.activationState == .foregroundActive) else {
            if lockTries > 0 { ScreenLog.log("mouse", "pointer lock retry stopped after \(lockTries) tries: \(held ? "held" : "not wanted now")") }
            lockRetry?.invalidate()
            lockRetry = nil
            lockTries = 0
            return
        }
        guard lockRetry == nil else { return }
        lockRetry = Timer.scheduledTimer(withTimeInterval: PointerLockRetry.interval, repeats: true) { [weak self] _ in
            MainActor.assumeIsolated { self?.askLockAgain() }
        }
    }

    /// Withdraws the request and makes it again. A request with no change does not make iPadOS decide again.
    private func askLockAgain() {
        checkLock()
        guard lockRetry != nil else { return }
        lockTries += 1
        if lockTries <= 5 || lockTries % 30 == 0 { ScreenLog.log("mouse", "pointer lock not given, try \(lockTries): \(lockReport())") }
        lockWithdrawn = true
        setNeedsUpdateOfPrefersPointerLocked()
        DispatchQueue.main.asyncAfter(deadline: .now() + 0.05) { [weak self] in
            self?.lockWithdrawn = false
            self?.setNeedsUpdateOfPrefersPointerLocked()
        }
    }

    /// What iPadOS can hold against the lock, for the log.
    private func lockReport() -> String {
        let window = view.window
        let scenes = UIApplication.shared.connectedScenes.map { "\($0.session.role.rawValue):\($0.activationState.rawValue)" }.sorted()
        let fills = MainActor.assumeIsolated { model.windowFillsScreen }
        var text = "key=\(window?.isKeyWindow == true) fillsScreen=\(fills) presented=\(presentedViewController.map { String(describing: type(of: $0)) } ?? "none") scenes=\(scenes)"
        if #available(iOS 27.0, *), let r = displayAccessory as? UISceneAccessoryRegistration { text += " display available=\(r.isAvailable)" }
        return text
    }
}
