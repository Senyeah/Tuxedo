// SPDX-License-Identifier: GPL-2.0-or-later
import UIKit

/// The one owner of the idle timer. Each feature holds its own reason, so one feature's end cannot let the screen lock under another.
@MainActor
enum KeepAwake {
    enum Reason: Hashable { case machine, screen, setup, install, export }
    private static var held: Set<Reason> = []

    static func set(_ reason: Reason, _ on: Bool) {
        if on { held.insert(reason) } else { held.remove(reason) }
        UIApplication.shared.isIdleTimerDisabled = !held.isEmpty
    }
}
