// SPDX-License-Identifier: GPL-2.0-or-later
/// When a session asks for Face ID, and when a machine's wallet is open. A machine asks once for each launch of the app
/// (oncePerLaunch): a start, a restart or a return from the background asks no more after a pass. The device locking
/// still asks again. The machine stays paused and hidden until the check passes.
/// Pure policy: SessionAuth does the check, SessionOwner follows the phase and opens KeychainStore with it.
struct SessionGate: Equatable {
    /// Face ID only, with no passcode fallback, for the session's check (SessionAuth). The owner chose the fallback.
    /// It does not bind the wallet's items to Face ID: they have no rule of their own (KeychainStore).
    static let faceIDOnly = false

    /// The owner chose it: one Face ID check for each launch of the app, not for each return from the background.
    static let oncePerLaunch = true
    /// A check passed in this launch of the app (every machine, every gate).
    static var passedThisLaunch = false

    enum Check: Equatable {
        case faceID
        case skippedForTest // TUX_AUTOPILOT: the session opens, the wallet stays locked

        /// Only the launch environment skips the check (devicectl launch -e), not a file in Documents.
        static func `for`(environment: [String: String]) -> Check {
            return environment["TUX_AUTOPILOT"] != nil ? .skippedForTest : .faceID
        }
    }

    /// A test that skipped the check unlocks the wallet only when it says so.
    static func testUnlock(environment: [String: String]) -> Bool { environment["TUX_AUTOPILOT_WALLET"] == "unlocked" }

    enum Phase: Equatable {
        case closed   // no session, or its machine stopped
        case checking // a check is on screen
        case open     // checked (or no check needed)
        case away     // the app is in the background
        case refused  // the check failed or was cancelled
    }

    enum Ask: Equatable {
        case check(Int) // show the check; its ticket
        case opened     // open with no check
        case nothing    // a check is on screen, or the session is open
    }

    let check: Check
    private(set) var phase = Phase.closed
    private(set) var ticket = 0
    private var testUnlocked = false

    private var once: Bool

    init(check: Check = .faceID, once: Bool = false) {
        self.check = check
        self.once = once
    }

    /// `require` is the machine's field. Missing: the present rule (oncePerLaunch).
    init(check: Check = .faceID, require: RequireFaceID?) {
        self.init(check: check, once: Self.once(for: require))
    }

    static func once(for require: RequireFaceID?) -> Bool { require?.once ?? oncePerLaunch }

    /// The machine about to start says how often to ask. An open session keeps what it has until it ends.
    mutating func apply(_ require: RequireFaceID?) {
        once = Self.once(for: require)
    }

    private var remembered: Bool { once && check == .faceID && Self.passedThisLaunch }

    /// Open after a real check, not one that a test skipped: the vault's entries need this (VaultExposure).
    var checked: Bool { phase == .open && check == .faceID }
    var secretsUnlocked: Bool { phase == .open && (check == .faceID || testUnlocked) }
    /// The guest's screen is hidden and the machine does not run.
    var covered: Bool { phase != .open }

    /// The guest is hidden on the phone and on every external screen. inactive: the scene is not active, as when
    /// the app switcher takes its picture. A stopped machine (closed) shows its card instead.
    func hidesGuest(inactive: Bool) -> Bool {
        guard check == .faceID, phase != .closed else { return false }
        return covered || inactive
    }

    enum Scene { case active, inactive, background }

    struct Away: Equatable {
        var lock: Bool  // leave(): lock the wallet, ask again on return
        var pause: Bool // pause the machine (the app itself is in the background)
    }

    /// The phone's scene in the background, or the device locking, locks the wallet even while an external
    /// screen's scene keeps the app active; the machine pauses only when the app is in the background.
    static func away(scene: Scene, appInBackground: Bool, deviceLocking: Bool) -> Away {
        Away(lock: scene == .background || appInBackground || deviceLocking, pause: appInBackground)
    }

    /// An external screen has no stopped card: it stays black whenever the session is not open, closed too.
    func blanksExternal(inactive: Bool) -> Bool {
        guard check == .faceID else { return false }
        return covered || inactive
    }

    /// At the start, back from the background, or again after a refusal.
    mutating func ask() -> Ask {
        switch phase {
        case .closed, .away, .refused:
            guard check == .faceID else {
                phase = .open
                return .opened
            }
            if remembered {
                phase = .open
                return .opened
            }
            phase = .checking
            ticket += 1
            return .check(ticket)
        case .checking, .open:
            return .nothing
        }
    }

    /// A check's result. A result for an older check, or after the app left, is ignored.
    mutating func checked(_ ticket: Int, passed: Bool) {
        guard phase == .checking, ticket == self.ticket else { return }
        phase = passed ? .open : .refused
        if passed && check == .faceID { Self.passedThisLaunch = true }
    }

    mutating func unlockForTest() {
        if check == .skippedForTest { testUnlocked = true }
    }

    /// The app went to the background: the wallet locks, and the next return asks again. After a pass in this
    /// launch (oncePerLaunch) an open session stays open, unless the device is locking.
    mutating func leave(deviceLocking: Bool = false) {
        guard phase == .open || phase == .checking else { return }
        if phase == .open && remembered && !deviceLocking { return }
        phase = .away
    }

    /// The session closed, or its machine stopped or restarts: the next start asks again.
    mutating func end() {
        phase = .closed
    }
}
