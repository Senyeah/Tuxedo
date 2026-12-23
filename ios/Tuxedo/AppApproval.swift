// SPDX-License-Identifier: GPL-2.0-or-later

/// The one Face ID approval of the app: it opens each machine's session and the vault. It has no limit while Tuxedo is
/// on the screen, and ends a set time after Tuxedo leaves it. Pure: AppLock has the clock, which counts while the device sleeps.
struct AppApproval: Equatable {
    /// Settings, "Ask for Face ID". The raw value is seconds.
    enum Grace: Int, CaseIterable {
        case immediately = 0, oneMinute = 60, fiveMinutes = 300, fifteenMinutes = 900, oneHour = 3600

        static let key = "tux.lock.graceSeconds"
        static let standard = Grace.fiveMinutes

        /// Missing: the default. A value that is not in the list reads as the strictest.
        static func read(_ stored: Any?) -> Grace {
            guard let stored else { return standard }
            return (stored as? Int).flatMap(Grace.init(rawValue:)) ?? .immediately
        }

        var title: String {
            switch self {
            case .immediately: return "Immediately"
            case .oneMinute: return "After 1 Minute"
            case .fiveMinutes: return "After 5 Minutes"
            case .fifteenMinutes: return "After 15 Minutes"
            case .oneHour: return "After 1 Hour"
            }
        }
    }

    private(set) var given = false
    /// When Tuxedo left the screen; nil while it is there.
    private(set) var leftAt: Double?
    /// Tuxedo left the screen after the pass, also if it is back.
    private(set) var leftSince = false
    private(set) var ticket = 0

    mutating func ask() -> Int {
        ticket += 1
        return ticket
    }

    /// False: an older check, or Tuxedo left during it.
    @discardableResult
    mutating func passed(_ ticket: Int) -> Bool {
        guard ticket == self.ticket else { return false }
        (given, leftAt, leftSince) = (true, nil, false)
        return true
    }

    /// The background, or the device locks. The first one starts the time.
    mutating func leave(at now: Double) {
        ticket += 1
        guard given else { return }
        leftSince = true
        if leftAt == nil { leftAt = now }
    }

    /// `deviceProtected`: a device that lost its passcode while Tuxedo was away keeps no approval.
    mutating func comeBack(at now: Double, grace: Grace, deviceProtected: Bool) {
        guard leftAt != nil else { return }
        if holds(at: now, grace: grace) && deviceProtected { leftAt = nil } else { end() }
    }

    mutating func end() {
        (given, leftAt, leftSince) = (false, nil, false)
    }

    func deadline(grace: Grace) -> Double? { leftAt.map { $0 + Double(grace.rawValue) } }

    /// `eachReturn`: the machine's own stricter rule, a pass since the last return.
    func holds(at now: Double, grace: Grace, eachReturn: Bool = false) -> Bool {
        guard given else { return false }
        if leftSince && (eachReturn || grace == .immediately) { return false }
        guard let deadline = deadline(grace: grace), let leftAt else { return true }
        return now >= leftAt && now < deadline
    }
}
