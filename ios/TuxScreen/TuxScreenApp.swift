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

    @MainActor
    init(model: ScreenModel) {
        self.model = model
        super.init(rootView: RootView(model: model))
        changes = NotificationCenter.default.publisher(for: .tuxScreenChanged).receive(on: DispatchQueue.main).sink { [weak self] _ in
            self?.setNeedsUpdateOfPrefersPointerLocked()
            self?.setNeedsUpdateOfHomeIndicatorAutoHidden()
            self?.setNeedsStatusBarAppearanceUpdate()
        }
    }

    @MainActor required dynamic init?(coder aDecoder: NSCoder) { fatalError("made in code") }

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
    override var prefersPointerLocked: Bool { MainActor.assumeIsolated { model.screen == .picture && model.settings.sendMouse && !model.settingsOpen } }
}
