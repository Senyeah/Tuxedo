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
        let window = UIWindow(windowScene: windowScene)
        window.rootViewController = ScreenHostingController(model: model)
        window.makeKeyAndVisible()
        self.window = window
    }

    func sceneDidBecomeActive(_ scene: UIScene) { AppDelegate.model.setActive(true) }
    func sceneWillResignActive(_ scene: UIScene) { AppDelegate.model.setActive(false) }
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

    override var prefersStatusBarHidden: Bool { true }
    override var prefersHomeIndicatorAutoHidden: Bool { true }
    override var preferredScreenEdgesDeferringSystemGestures: UIRectEdge { .all }
    override var prefersPointerLocked: Bool { MainActor.assumeIsolated { model.screen == .picture } }
}
