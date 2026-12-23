// SPDX-License-Identifier: GPL-2.0-or-later
import Foundation
import LocalAuthentication

/// The Face ID check behind the app's one approval (AppLock, which is the only caller). With the passcode as the
/// fallback (SessionGate.faceIDOnly). The wallet's Keychain items open with the session (KeychainStore).
enum SessionAuth {
    static var policy: LAPolicy { SessionGate.faceIDOnly ? .deviceOwnerAuthenticationWithBiometrics : .deviceOwnerAuthentication }

    enum Outcome {
        case passed
        case failed(String)
    }

    /// The context of the last check that passed, for the first-start password read (one Face ID prompt for a Start).
    private static var passed: LAContext?

    static func recentContext() -> LAContext? { passed }

    /// The app left the screen or the device locked: no read may reuse the check.
    static func clearContext() {
        passed?.invalidate()
        passed = nil
    }

    /// Face ID or a passcode is set up now.
    static var available: Bool {
        #if targetEnvironment(simulator)
        return true
        #else
        return LAContext().canEvaluatePolicy(policy, error: nil)
        #endif
    }

    #if targetEnvironment(simulator)
    /// TUX_SIM_FACE_ID: the simulator's own Face ID (Features > Face ID) is asked.
    private static let simulated = ProcessInfo.processInfo.environment["TUX_SIM_FACE_ID"] != nil
    #endif

    static func check(_ name: String, reason: String? = nil) async -> Outcome {
        #if targetEnvironment(simulator)
        if !simulated {
            TuxLog.log("session", "face id: skipped in the simulator")
            return .passed
        }
        #endif
        let context = LAContext()
        context.localizedCancelTitle = "Not Now"
        var error: NSError?
        guard context.canEvaluatePolicy(policy, error: &error) else {
            TuxLog.log("session", "face id: not available (\(error?.code ?? 0))")
            return .failed(message(error))
        }
        do {
            try await context.evaluatePolicy(policy, localizedReason: reason ?? "Unlock \(name) and its saved passwords.")
            TuxLog.log("session", "face id: passed")
            passed = context
            return .passed
        } catch {
            TuxLog.log("session", "face id: refused (\((error as NSError).code))")
            return .failed(message(error as NSError))
        }
    }

    private static func message(_ error: NSError?) -> String {
        switch LAError.Code(rawValue: error?.code ?? 0) {
        case .userCancel, .appCancel, .systemCancel, .userFallback:
            return "Face ID was cancelled."
        case .passcodeNotSet:
            return "Set a passcode for this device in Settings, Face ID & Passcode. Tuxedo needs Face ID or the passcode to open a machine."
        case .biometryNotEnrolled:
            return "Set up Face ID in Settings, Face ID & Passcode."
        case .biometryLockout:
            return "Face ID is locked. Unlock the device with its passcode, then try again."
        case .authenticationFailed:
            return "Face ID did not recognise you."
        default:
            return error?.localizedDescription ?? "Face ID did not pass."
        }
    }
}
