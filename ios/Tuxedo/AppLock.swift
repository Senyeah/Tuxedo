// SPDX-License-Identifier: GPL-2.0-or-later
import SwiftUI

/// The app's one Face ID approval (AppApproval) with the real clock and check. SessionOwner and VaultSession ask here.
@MainActor
final class AppLock: ObservableObject {
    static let shared = AppLock()

    @Published private(set) var approval = AppApproval()
    /// Tuxedo is in the background: the list's pictures go before the app switcher takes its own.
    @Published private(set) var away = false
    /// The approval ended while Tuxedo was away.
    var ended: (() -> Void)?

    private var timer: Task<Void, Never>?
    private var running: Task<SessionAuth.Outcome, Never>?

    private init() {
        for name in [UIApplication.didEnterBackgroundNotification, UIApplication.protectedDataWillBecomeUnavailableNotification] {
            NotificationCenter.default.addObserver(forName: name, object: nil, queue: .main) { _ in
                MainActor.assumeIsolated { AppLock.shared.leave() }
            }
        }
    }

    /// Seconds that go on while the device sleeps, as hv_secrets_set_deadline counts them.
    static func now() -> Double { Double(clock_gettime_nsec_np(CLOCK_MONOTONIC_RAW)) / 1e9 }

    var grace: AppApproval.Grace { .read(UserDefaults.standard.object(forKey: AppApproval.Grace.key)) }

    func holds(_ rule: RequireFaceID? = nil) -> Bool {
        approval.holds(at: Self.now(), grace: grace, eachReturn: rule == .everyReturn)
    }

    /// Every place that sees Tuxedo leave calls this: only the first call counts.
    func leave() {
        SessionAuth.clearContext()
        running = nil
        if !away { away = true }
        let first = approval.leftAt == nil
        approval.leave(at: Self.now())
        guard first, let deadline = approval.deadline(grace: grace) else { return }
        KeychainStore.shared.setDeadline(deadline) // iOS can stop this task and let the guest run on for a moment
        timer?.cancel()
        let left = deadline - Self.now()
        timer = Task { [weak self] in
            try? await Task.sleep(for: .seconds(max(left, 0)), clock: .continuous)
            guard !Task.isCancelled else { return }
            self?.end()
        }
    }

    /// Tuxedo is on the screen again.
    func comeBack() {
        if away { away = false }
        guard approval.leftAt != nil else { return }
        approval.comeBack(at: Self.now(), grace: grace, deviceProtected: SessionAuth.available)
        if approval.given { stopTime() } else { end() }
    }

    private func end() {
        approval.end()
        TuxLog.log("session", "face id: the approval ended")
        KeychainStore.shared.setUnlocked(false)
        stopTime()
        ended?()
    }

    private func stopTime() {
        timer?.cancel()
        timer = nil
        KeychainStore.shared.setDeadline(nil)
    }

    /// Asks now. Two screens that ask at the same time share one check.
    func ask(_ name: String, reason: String? = nil) async -> SessionAuth.Outcome {
        if let running { return await running.value }
        let ticket = approval.ask()
        let task = Task { await SessionAuth.check(name, reason: reason) }
        running = task
        let outcome = await task.value
        if running == task { running = nil }
        if case .passed = outcome, !approval.passed(ticket) { return .failed("Face ID was cancelled.") }
        if case .passed = outcome { stopTime() }
        return outcome
    }

    /// For a step that needs the approval and no session.
    func ensure(_ name: String, reason: String? = nil, rule: RequireFaceID? = nil) async -> Bool {
        if holds(rule) { return true }
        if case .passed = await ask(name, reason: reason) { return true }
        return false
    }

    #if DEBUG
    func approveForScreenshot() { approval.passed(approval.ask()) }
    #endif
}
