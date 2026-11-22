// SPDX-License-Identifier: GPL-2.0-or-later
import UIKit

/// The app's UIKit delegate, for what SwiftUI's App cannot express.
final class TuxAppDelegate: NSObject, UIApplicationDelegate {
    /// The installer reopens its download session at every launch: a transfer that the system kept finds it again.
    func application(_ application: UIApplication, didFinishLaunchingWithOptions launchOptions: [UIApplication.LaunchOptionsKey: Any]? = nil) -> Bool {
        Task { @MainActor in LinuxInstaller.shared.start() }
        return true
    }

    /// The system woke the app for a download task that ended while it was away: it calls `completionHandler` when done.
    func application(_ application: UIApplication, handleEventsForBackgroundURLSession identifier: String, completionHandler: @escaping () -> Void) {
        let done = UncheckedBox(completionHandler)
        Task { @MainActor in LinuxInstaller.shared.backgroundEvents(done: { done.value() }) }
    }

    /// Before iOS 27 the external display scene connects through Info.plist's
    /// UIWindowSceneSessionRoleExternalDisplayNonInteractive entry (ExternalDisplaySceneDelegate).
    /// With the SwiftUI lifecycle UIKit asks here for the application role only, never for that
    /// one, with or without the plist entry; this records what it is asked so a device log shows it.
    func application(_ application: UIApplication, configurationForConnecting session: UISceneSession,
                     options: UIScene.ConnectionOptions) -> UISceneConfiguration {
        let config = UISceneConfiguration(name: nil, sessionRole: session.role)
        TuxLog.log("display", "scene configuration asked for role \(session.role.rawValue)")
        if session.role == .windowExternalDisplayNonInteractive, LegacyExternalDisplay.offeredToAppDelegate {
            config.delegateClass = ExternalDisplaySceneDelegate.self
        }
        return config
    }
}
