// SPDX-License-Identifier: GPL-2.0-or-later
import UIKit

/// Lowers the iPad's brightness while the screen is only a trackpad and nobody touches it (DimLogic decides when).
/// The brightness is the system's, so every way out restores it, and a copy is kept in UserDefaults for a crash.
@MainActor
final class ScreenDimmer {
    private static let storedKey = "screen.dimRestoreBrightness"

    /// The screen to dim: the iPad's own, from the scene.
    var screen: () -> UIScreen? = { nil }
    private var logic = DimLogic()
    private var original: CGFloat?
    private var task: Task<Void, Never>?
    private var terminate: NSObjectProtocol?

    /// The brightness the last run left behind, if it ended while dimmed. Set once a screen is known.
    private var pending: CGFloat?

    init() {
        let d = UserDefaults.standard
        if d.object(forKey: Self.storedKey) != nil { pending = CGFloat(d.double(forKey: Self.storedKey)) }
        terminate = NotificationCenter.default.addObserver(forName: UIApplication.willTerminateNotification, object: nil, queue: .main) { [weak self] _ in
            MainActor.assumeIsolated { self?.restoreNow("app terminates") }
        }
    }

    /// A scene exists: the brightness of an earlier run that ended dimmed goes back.
    func sceneReady() {
        guard let value = pending, let screen = screen() else { return }
        pending = nil
        UserDefaults.standard.removeObject(forKey: Self.storedKey)
        screen.brightness = value
        ScreenLog.log("dim", "brightness \(String(format: "%.2f", value)) restored: the last run ended while dimmed")
    }

    private var clock: TimeInterval { ProcessInfo.processInfo.systemUptime }

    /// Dimming is allowed or not. Not allowed restores at once.
    func setEligible(_ on: Bool, why: String) {
        let was = logic.eligible
        apply(logic.setEligible(on, now: clock), why: why)
        if was != on { ScreenLog.log("dim", "dimming \(on ? "armed: \(Int(DimLogic.idleLimit)) s without a touch" : "off") (\(why))") }
        if on { schedule() } else { task?.cancel(); task = nil }
    }

    /// Any touch on the window.
    func touch() {
        apply(logic.touch(now: clock), why: "touch")
        schedule()
    }

    func restoreNow(_ why: String) {
        apply(logic.setEligible(false, now: clock), why: why)
        task?.cancel()
        task = nil
    }

    private func schedule() {
        guard task == nil, let at = logic.nextWake else { return }
        task = Task { [weak self] in
            let wait = at - ProcessInfo.processInfo.systemUptime
            if wait > 0 { try? await Task.sleep(nanoseconds: UInt64(wait * 1e9) + 1_000_000) }
            guard !Task.isCancelled, let self else { return }
            self.task = nil
            self.apply(self.logic.tick(now: self.clock), why: "idle")
            self.schedule()
        }
    }

    private func apply(_ action: DimLogic.Action?, why: String) {
        guard let action, let screen = screen() else { return }
        switch action {
        case .dim:
            let before = screen.brightness
            original = before
            UserDefaults.standard.set(Double(before), forKey: Self.storedKey)
            screen.brightness = DimLogic.level(original: before)
            ScreenLog.log("dim", "dimmed brightness \(String(format: "%.2f", before)) -> \(String(format: "%.2f", screen.brightness)) (\(why))")
        case .restore:
            guard let value = original else { return }
            screen.brightness = value
            original = nil
            UserDefaults.standard.removeObject(forKey: Self.storedKey)
            ScreenLog.log("dim", "restored brightness \(String(format: "%.2f", value)) (\(why))")
        }
    }
}
